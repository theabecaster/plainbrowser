import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Each signed-in session keeps its store in a folder of its own (`<root>/Stores/<name>`,
/// docs/decisions.md, "Messages engine: one owner for every task"): an upgrade from a build that
/// kept the store at the root keeps the signed-in person's data, and nothing of a signed-out
/// session outlives a launch.
@Suite(.serialized, .timeLimit(.minutes(3))) struct SessionStoreFolderTests {
    let server = FakeServer()
    static let base = URL(string: "https://fake.invalid")!

    private func stores(_ root: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "Stores").path)) ?? []).sorted()
    }

    /// Today's TestFlight build kept `messages.sqlite`, its WAL and `Attachments` at the root and
    /// wrote no `store` in `session.json`. The next start moves them into the session's own folder
    /// before it opens the store: the conversation and its messages are still there.
    @Test func anUpgradeKeepsTheSignedInPersonsData() async throws {
        let folder = StoreFolder("plain-store-upgrade")
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        let root = folder.url
        try await folder.run {
            let secrets = InMemorySecretStore()
            let ana = folder.add(await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: root))
            let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
            try await ana.signUp(name: "ana", handle: "ana")
            try await ben.signUp(name: "ben", handle: "ben")
            await ana.engine.setActive(true)
            let friend = try await ana.engine.lookUp(handle: "ben")
            let conversation = try await ana.engine.openConversation(withAccount: friend.id)
            _ = await ana.send("kept across the upgrade", in: conversation)
            try await eventually("sent") { await ana.texts(in: conversation) == ["kept across the upgrade"] }
            let name = try #require(await ana.engine.session?.store)
            #expect(try #require(await ana.shutDown()))

            // The old layout: the store's files at the root, no folder named in the session.
            let fm = FileManager.default
            let old = MessagesEngine.storesFolder(root).appending(path: name)
            for file in try fm.contentsOfDirectory(atPath: old.path) {
                try fm.moveItem(at: old.appending(path: file), to: root.appending(path: file))
            }
            try fm.removeItem(at: MessagesEngine.storesFolder(root))
            let sessionURL = root.appending(path: "session.json")
            var session = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: sessionURL)) as? [String: Any])
            session["store"] = nil
            try JSONSerialization.data(withJSONObject: session).write(to: sessionURL)
            #expect(fm.fileExists(atPath: root.appending(path: "messages.sqlite").path))

            let upgraded = folder.add(await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: root))
            try await eventually("ready after the upgrade") { await upgraded.probe.account.isReady }
            #expect(await upgraded.texts(in: conversation) == ["kept across the upgrade"])
            #expect(!fm.fileExists(atPath: root.appending(path: "messages.sqlite").path))
            #expect(stores(root).count == 1)
            #expect(try #require(await upgraded.engine.storeFolder).deletingLastPathComponent().lastPathComponent == "Stores")
            await ben.engine.setActive(false)
        }
    }

    /// A store folder no signed-in session names (a Sign Out whose last task never ended, a crash
    /// during an erase) goes at the next start; the signed-in session's stays.
    @Test func aStartRemovesEveryStoreButTheSignedInOnes() async throws {
        let folder = StoreFolder("plain-store-sweep")
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        let root = folder.url
        try await folder.run {
            let secrets = InMemorySecretStore()
            let ana = folder.add(await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: root))
            try await ana.signUp(name: "ana", handle: "ana")
            let name = try #require(await ana.engine.session?.store)
            #expect(try #require(await ana.shutDown()))
            // What an ended session left: a folder with a store's files in it.
            let stray = MessagesEngine.storesFolder(root).appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: stray.appending(path: "Attachments"), withIntermediateDirectories: true)
            try Data("old".utf8).write(to: stray.appending(path: "messages.sqlite"))
            #expect(stores(root).count == 2)

            let again = folder.add(await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: root))
            try await eventually("ready again") { await again.probe.account.isReady }
            #expect(stores(root) == [name])
        }
    }
}
