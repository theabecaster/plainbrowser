import BrowserCore
@testable import FeatureUI
import Foundation
import Storage
import Testing

@MainActor
@Suite struct PackagesModelTests {
    private let ups = PackageCodes.recognize("Tracking: 1Z999AA10123456784", apple: [])[0]

    @Test func savingFillsAtOnceAndKeepsTheName() async throws {
        let model = PackagesModel(store: try AppDatabase.inMemory())
        await model.reload()
        #expect(model.isLoaded && model.packages.isEmpty)
        let saved = await model.save(ups, name: "Speakers")
        #expect(saved?.name == "Speakers")
        #expect(model.savedKeys == [ups.key])
        #expect(model.package(forKey: ups.key)?.name == "Speakers")
        #expect(model.package(forKey: ups.key)?.carrier == .ups)
    }

    @Test func savingAgainRenames() async throws {
        let model = PackagesModel(store: try AppDatabase.inMemory())
        await model.save(ups, name: "Speakers")
        await model.save(ups, name: "Shoes")
        #expect(model.packages.map(\.name) == ["Shoes"])
    }

    @Test func receivedAndDeletedPackagesAreForgotten() async throws {
        let model = PackagesModel(store: try AppDatabase.inMemory())
        var forgotten: [String] = []
        model.onForget = { forgotten += $0 }
        let saved = try #require(await model.save(ups, name: "Speakers"))
        await model.setReceived(saved, true)
        #expect(model.packages.first?.isReceived == true)
        #expect(forgotten == [ups.key])
        await model.remove(try #require(model.packages.first))
        #expect(model.packages.isEmpty && model.savedKeys.isEmpty)
    }
}

/// Live status (docs/messages-api.md §16b) through a made-up source: only due keys are asked,
/// delivered marks received and forgets, signed out asks for a sign-in, failures back off.
@MainActor
@Suite struct PackagesStatusModelTests {
    /// Answers from the last-character rule, or the error it is told to throw; records what it
    /// was asked.
    nonisolated final class FakeSource: PackageStatusSource, @unchecked Sendable {
        private let lock = NSLock()
        private var _asked: [[String]] = []
        private var _forgotten: [String] = []
        var error: PackageStatusSourceError?
        var failure: PackageStatusAnswer.Failure?

        var asked: [[String]] { lock.withLock { _asked } }
        var forgotten: [String] { lock.withLock { _forgotten } }

        func status(_ requests: [PackageStatusRequest]) async throws -> [PackageStatusAnswer] {
            lock.withLock { _asked.append(requests.map(\.code)) }
            if let error { throw error }
            return requests.map { request in
                if let failure { return .failure(key: request.code, failure, retryAfter: nil) }
                return .status(PackageStatusFake.status(for: request.code, carrierName: nil, now: Date()))
            }
        }

        func forget(_ keys: [String]) async -> Bool {
            lock.withLock { _forgotten += keys }
            return true
        }
    }

    private func code(_ key: String) -> PackageCode {
        PackageCode(range: NSRange(location: 0, length: key.utf16.count), written: key, key: key, carrier: .ups, isStrong: true)
    }

    @Test func deliveredIsMarkedReceivedAndForgotten() async throws {
        let model = PackagesModel(store: try AppDatabase.inMemory())
        let source = FakeSource()
        model.statusSource = source
        await model.save(code("AAAAAA5"), name: "Lamp")
        await model.save(code("AAAAAA1"), name: "Chair")
        await model.refreshStatuses(reason: .opened)
        #expect(source.asked.map { Set($0) } == [["AAAAAA5", "AAAAAA1"]])
        #expect(model.package(forKey: "AAAAAA5")?.isReceived == true)
        #expect(model.package(forKey: "AAAAAA1")?.isReceived == false)
        #expect(model.statuses["AAAAAA5"]?.state == .delivered)
        #expect(model.statuses["AAAAAA1"]?.state == .inTransit)
        #expect(source.forgotten == ["AAAAAA5"])
        #expect(!model.needsSignIn)

        // Nothing is due now: no second ask.
        await model.refreshStatuses(reason: .opened)
        #expect(source.asked.count == 1)
    }

    @Test func signedOutAsksForASignIn() async throws {
        let model = PackagesModel(store: try AppDatabase.inMemory())
        let source = FakeSource()
        source.error = .signedOut
        model.statusSource = source
        await model.save(code("AAAAAA1"), name: "Chair")
        await model.refreshStatuses(reason: .opened)
        #expect(model.needsSignIn)
        #expect(model.statuses.isEmpty)

        source.error = nil
        await model.refreshStatuses(reason: .opened)
        #expect(!model.needsSignIn, "signed out writes nothing, so the key is asked again")
        #expect(model.statuses["AAAAAA1"]?.state == .inTransit)
    }

    @Test func unavailableBacksOff() async throws {
        let store = try AppDatabase.inMemory()
        let model = PackagesModel(store: store)
        let source = FakeSource()
        source.failure = .unavailable
        model.statusSource = source
        await model.save(code("AAAAAA1"), name: "Chair")
        await model.refreshStatuses(reason: .opened)
        let record = try #require(try await store.packageStatuses()["AAAAAA1"])
        #expect(record.failures == 1)
        #expect((record.retryAfter ?? .distantPast) > Date())
        await model.refreshStatuses(reason: .opened)
        #expect(source.asked.count == 1, "backing off: not asked again")
    }

    @Test func rateLimitedHoldsEveryKey() async throws {
        let store = try AppDatabase.inMemory()
        let model = PackagesModel(store: store)
        let source = FakeSource()
        source.error = .rateLimited(retryAfter: 900)
        model.statusSource = source
        await model.save(code("AAAAAA1"), name: "Chair")
        await model.save(code("AAAAAA2"), name: "Desk")
        await model.refreshStatuses(reason: .opened)
        let records = try await store.packageStatuses()
        #expect(records.values.allSatisfy { $0.failures == 1 && ($0.retryAfter ?? .distantPast) > Date().addingTimeInterval(800) })
        #expect(records.count == 2)
    }

    @Test func receivedAndUnsavedAreNeverAsked() async throws {
        let model = PackagesModel(store: try AppDatabase.inMemory())
        let source = FakeSource()
        model.statusSource = source
        let saved = try #require(await model.save(code("AAAAAA1"), name: "Chair"))
        await model.setReceived(saved, true)
        await model.refreshStatuses(reason: .opened)
        #expect(source.asked.isEmpty)
        #expect(source.forgotten.contains("AAAAAA1"))
    }

    @Test func stripsAskAtMostOncePerInterval() async throws {
        let store = try AppDatabase.inMemory()
        let model = PackagesModel(store: store)
        let source = FakeSource()
        model.statusSource = source
        await model.save(code("AAAAAA1"), name: "Chair")
        await model.refreshStatuses(reason: .strip)
        // The answer gone, the key is due again: only the strips' interval holds the second ask.
        try await store.deletePackageStatus(key: "AAAAAA1")
        await model.refreshStatuses(reason: .strip)
        #expect(source.asked.count == 1)
        await model.refreshStatuses(reason: .opened)
        #expect(source.asked.count == 2, "opening Packages is not held")
    }
}

/// A forget the server didn't take (no answer, or 503 when a stop isn't confirmed) goes again
/// later, waiting longer each time up to an hour; one that goes through ends the wait.
@Suite struct ForgetBackoffTests {
    @Test func failuresDoubleTheWaitUpToTheCap() async {
        let backoff = ForgetBackoff()
        let start = Date(timeIntervalSince1970: 1_000_000)
        #expect(await backoff.mayTry(at: start))
        await backoff.failed(at: start)
        #expect(await !backoff.mayTry(at: start.addingTimeInterval(FixedChoices.packageStatusFirstBackoff - 1)))
        #expect(await backoff.mayTry(at: start.addingTimeInterval(FixedChoices.packageStatusFirstBackoff)))
        var now = start
        for _ in 0..<12 { await backoff.failed(at: now); now = now.addingTimeInterval(1) }
        #expect(await !backoff.mayTry(at: now.addingTimeInterval(FixedChoices.packageStatusMaxBackoff - 2)))
        #expect(await backoff.mayTry(at: now.addingTimeInterval(FixedChoices.packageStatusMaxBackoff)))
        await backoff.succeeded()
        #expect(await backoff.mayTry(at: now))
    }
}
