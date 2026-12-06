import BrowserCore
import Foundation
import MessagesCore
@testable import Nearby
import Testing

/// The Wi-Fi transport under People Nearby (docs/research/nearby.md).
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

    /// A bundle with these Info.plist keys, in a temporary folder.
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
        // Ana checked just now: not due again until the interval passes.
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

    /// Two transports in one process find each other over Bonjour, never themselves, and a
    /// stopped one is no longer heard. It needs a network with multicast: opt in with
    /// `PLAIN_NEARBY_LIVE=1` (a test Mac over SSH has Local Network access, TN3179).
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

        // A rotated token: the new one is heard, and the old one goes from the list.
        let rotated = NearbyCard.broadcast(NearbyCard.makeToken())
        b.advertise(rotated)
        for _ in 0..<30 where !heardA.broadcasts.contains(rotated) { try await Task.sleep(for: .seconds(1)) }
        #expect(heardA.broadcasts.contains(rotated))

        // B stops: within a check or two, A hears nothing more from it.
        b.stop()
        try await Task.sleep(for: .seconds(3))
        let count = heardA.broadcasts.count
        try await Task.sleep(for: .seconds(FixedChoices.nearbyProbeInterval * 2))
        #expect(heardA.broadcasts.count == count)
    }
}

