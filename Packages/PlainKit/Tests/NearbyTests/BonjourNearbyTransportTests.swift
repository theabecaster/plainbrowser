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

