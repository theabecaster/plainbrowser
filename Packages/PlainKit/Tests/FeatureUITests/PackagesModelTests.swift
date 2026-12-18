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
