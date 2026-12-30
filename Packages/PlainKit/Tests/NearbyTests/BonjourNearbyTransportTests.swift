import BrowserCore
import Foundation
import MessagesCore
@testable import Nearby
import Testing

@MainActor
@Suite struct BonjourNearbyTransportTests {
    @MainActor final class Heard {
        var events: [NearbyTransportEvent] = []
        var broadcasts: [String] { events.compactMap { if case .heard(let b) = $0 { b } else { nil } } }
    }

    func defaults() -> UserDefaults {
        let name = "nearby-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    func bundle(_ info: [String: Any]) throws -> Bundle {
        let url = FileManager.default.temporaryDirectory.appending(path: "nearby-\(UUID().uuidString).bundle")
        try FileManager.default.createDirectory(at: url.appending(path: "Contents"), withIntermediateDirectories: true)
        var info = info
        info["CFBundleIdentifier"] = "test.nearby.\(UUID().uuidString)"
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: url.appending(path: "Contents/Info.plist"))
        return try #require(Bundle(url: url))
    }

    @Test func availableOnlyWithTheLocalNetworkStringAndTheService() throws {
        let full: [String: Any] = ["NSLocalNetworkUsageDescription": "x", "NSBonjourServices": [BonjourNearbyTransport.serviceType]]
        #expect(BonjourNearbyTransport.isAvailable(in: try bundle(full)))
        #expect(!BonjourNearbyTransport.isAvailable(in: try bundle(["NSLocalNetworkUsageDescription": "x"])))
        #expect(!BonjourNearbyTransport.isAvailable(in: try bundle(["NSBonjourServices": [BonjourNearbyTransport.serviceType]])))
        #expect(!BonjourNearbyTransport.isAvailable(in: try bundle(["NSLocalNetworkUsageDescription": "x", "NSBonjourServices": ["_other._tcp"]])))
    }

    @Test func theExplanationShowsUntilThePersonContinuedOnce() {
        let defaults = defaults()
        let transport = BonjourNearbyTransport(defaults: defaults)
        #expect(transport.authorization == .notDetermined)
        transport.start { _ in }
        transport.stop()
        #expect(transport.authorization == .allowed)
        #expect(BonjourNearbyTransport(defaults: defaults).authorization == .allowed)
    }

    /// A flood of phones that never answer can't take the checks from someone on the list: who
    /// answered lately goes first, then newcomers, and the ones that keep missing wait longer.
    @Test func answeringPeopleAreCheckedFirstAndMissingOnesBackOff() {
        typealias S = BonjourNearbyTransport.Standing
        var standings: [String: S] = [:]
        for i in 0..<60 { standings["fake\(i)"] = S(lastProbe: 0, misses: FixedChoices.nearbyProbeMisses) }
        standings["recent-fake"] = S(lastProbe: 50, misses: FixedChoices.nearbyProbeMisses)
        standings["ana"] = S(lastProbe: 90, lastAnswer: 90)
        standings["new"] = S()
        standings["busy"] = S(lastProbe: 0, lastAnswer: 95, probing: true)
        let due = BonjourNearbyTransport.due(standings, now: 100)
        #expect(Array(due.prefix(2)) == ["ana", "new"])
        #expect(!due.contains("recent-fake"))
        #expect(!due.contains("busy"))
        #expect(due.count == 62)
        // Not due again until the interval passes.
        standings["ana"] = S(lastProbe: 100, lastAnswer: 100)
        #expect(!BonjourNearbyTransport.due(standings, now: 105).contains("ana"))
        #expect(BonjourNearbyTransport.due(standings, now: 110).first == "ana")
    }

    @Test func aNewcomerTakesThePlaceOfThePhoneThatMissesMost() {
        typealias S = BonjourNearbyTransport.Standing
        var standings: [String: S] = ["ana": S(lastAnswer: 90), "ben": S(misses: FixedChoices.nearbyProbeMisses - 1)]
        #expect(BonjourNearbyTransport.evictee(standings) == nil)
        standings["fake1"] = S(misses: FixedChoices.nearbyProbeMisses)
        standings["fake2"] = S(misses: FixedChoices.nearbyProbeMisses + 4)
        #expect(BonjourNearbyTransport.evictee(standings) == "fake2")
    }

    // MARK: The owner's test, 2026-12-07: Local Network asked for the first time

    func until(_ seconds: Double = 2, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func scripted() -> (BonjourNearbyTransport, ScriptedBonjourStack, Heard) {
        let parts = ScriptedBonjourStack()
        let transport = BonjourNearbyTransport(defaults: defaults(), stack: parts.stack, timeScale: 0.01)
        let heard = Heard()
        transport.start { heard.events.append($0) }
        return (transport, parts, heard)
    }

    /// iOS refuses Bonjour while its Local Network alert is still up (TN3179): a browser refused
    /// then is dead, and a listener made then never registers. So nothing is advertised until the
    /// browser is ready, and a refused browser is made again until the person answers.
    @Test func aRefusalUnderTheAlertRecoversOnceAllowed() async throws {
        let (transport, parts, heard) = scripted()
        defer { transport.stop() }
        transport.advertise(NearbyCard.broadcast(NearbyCard.makeToken()))
        await until { parts.browsers.first?.queue != nil }
        parts.browsers[0].say(.failed(denied: true))
        await until { heard.events.contains(.radio(.unauthorized)) }
        #expect(heard.events.contains(.radio(.unauthorized)))
        #expect(parts.listeners.isEmpty, "nothing advertised while Local Network is refused")
        await until { parts.browsers.count >= 2 && parts.browsers.last?.queue != nil }
        #expect(parts.browsers.count >= 2, "a refused browser is made again")
        #expect(parts.browsers[0].cancelled)
        parts.browsers.last!.say(.ready)
        await until { heard.events.last == .radio(.ready) && !parts.listeners.isEmpty }
        #expect(heard.events.last == .radio(.ready))
        #expect(parts.listeners.count == 1, "advertised once Local Network is allowed")
    }

    /// The other way iOS reports a refusal.
    @Test func aBrowserWaitingOnARefusalIsMadeAgain() async {
        let (transport, parts, heard) = scripted()
        defer { transport.stop() }
        await until { parts.browsers.first?.queue != nil }
        parts.browsers[0].say(.waiting(denied: true))
        await until { parts.browsers.count >= 2 }
        #expect(heard.events.contains(.radio(.unauthorized)))
        #expect(parts.browsers.count >= 2)
    }

    /// Under the same name.
    @Test func aListenerThatFailsOrNeverRegistersIsMadeAgain() async {
        let (transport, parts, _) = scripted()
        defer { transport.stop() }
        let name = NearbyCard.broadcast(NearbyCard.makeToken())
        transport.advertise(name)
        await until { parts.browsers.first?.queue != nil }
        parts.browsers[0].say(.ready)
        await until { parts.listeners.first?.queue != nil }
        parts.listeners[0].say(.failed(denied: true))
        await until { parts.listeners.count >= 2 && parts.listeners.last?.queue != nil }
        #expect(parts.listeners.count == 2, "a failed listener is made again")
        #expect(parts.listeners[0].cancelled)
        #expect(parts.listeners[1].name == name)
        // Ready, but never registered: made again after the timeout.
        parts.listeners[1].say(.ready)
        await until { parts.listeners.count >= 3 }
        #expect(parts.listeners.count == 3, "a listener that never registers is made again")
        await until { parts.listeners.last?.queue != nil }
        parts.listeners[2].say(.ready)
        parts.listeners[2].register()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(parts.listeners.count == 3)
        #expect(!parts.listeners[2].cancelled)
    }

    @Test func answeringPhonesAreHeard() async {
        let (transport, parts, heard) = scripted()
        defer { transport.stop() }
        let mine = NearbyCard.broadcast(NearbyCard.makeToken())
        let ana = NearbyCard.broadcast(NearbyCard.makeToken()), gone = NearbyCard.broadcast(NearbyCard.makeToken())
        parts.answering = [ana, mine]
        transport.advertise(mine)
        await until { parts.browsers.first?.queue != nil }
        parts.browsers[0].say(.ready)
        parts.browsers[0].list([ana, gone, mine, "Living Room Printer"])
        await until { heard.broadcasts.contains(ana) }
        #expect(heard.broadcasts.contains(ana))
        #expect(!heard.broadcasts.contains(gone))
        #expect(!heard.broadcasts.contains(mine))
        #expect(heard.events.contains(.localNetwork(NearbyCard.lanKey("192.168.1.0/24"))))
    }

    /// It needs a network with multicast: opt in with `PLAIN_NEARBY_LIVE=1` (a test Mac over SSH
    /// has Local Network access, TN3179).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLAIN_NEARBY_LIVE"] == "1"))
    func twoPhonesHearEachOtherAndNotThemselves() async throws {
        let a = BonjourNearbyTransport(defaults: defaults()), b = BonjourNearbyTransport(defaults: defaults())
        let heardA = Heard(), heardB = Heard()
        let tokenA = NearbyCard.broadcast(NearbyCard.makeToken()), tokenB = NearbyCard.broadcast(NearbyCard.makeToken())
        a.start { heardA.events.append($0) }
        b.start { heardB.events.append($0) }
        a.advertise(tokenA)
        b.advertise(tokenB)
        defer { a.stop(); b.stop() }
        for _ in 0..<30 where !(heardA.broadcasts.contains(tokenB) && heardB.broadcasts.contains(tokenA)) {
            try await Task.sleep(for: .seconds(1))
        }
        #expect(heardA.events.contains(.radio(.ready)))
        #expect(heardA.broadcasts.contains(tokenB))
        #expect(heardB.broadcasts.contains(tokenA))
        #expect(!heardA.broadcasts.contains(tokenA))
        #expect(!heardB.broadcasts.contains(tokenB))

        let rotated = NearbyCard.broadcast(NearbyCard.makeToken())
        b.advertise(rotated)
        for _ in 0..<30 where !heardA.broadcasts.contains(rotated) { try await Task.sleep(for: .seconds(1)) }
        #expect(heardA.broadcasts.contains(rotated))

        b.stop()
        try await Task.sleep(for: .seconds(3))
        let count = heardA.broadcasts.count
        try await Task.sleep(for: .seconds(FixedChoices.nearbyProbeInterval * 2))
        #expect(heardA.broadcasts.count == count)
    }
}

