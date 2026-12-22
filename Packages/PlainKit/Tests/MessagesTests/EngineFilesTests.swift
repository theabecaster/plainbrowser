import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

@Suite(.serialized)
struct EngineFilesTests {
    private final class WeakBox: @unchecked Sendable {
        weak var engine: MessagesEngine?

        init(_ engine: MessagesEngine) {
            self.engine = engine
        }
    }

    private static func filesUnder(_ folder: URL) -> [String] {
        let prefix = folder.path
        let resolvedPrefix = folder.resolvingSymlinksInPath().path
        return openFilePaths().filter { $0.hasPrefix(prefix) || $0.hasPrefix(resolvedPrefix) }
    }

    private static func isMessagesSQLite(_ path: String) -> Bool {
        path.split(separator: "/", omittingEmptySubsequences: true).last.map { $0.hasPrefix("messages.sqlite") } ?? false
    }

    @Test func signingOutClosesTheAccountsDatabase() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "engine-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let server = FakeServer()
        let device = await TestDevice.make(transport: server, baseURL: ResetProofTests.base, secret: "s", directory: folder)
        try await device.signUp(name: "ana", handle: "ana")

        var counts: [Int] = []
        for _ in 1...5 {
            try await device.engine.signOut()
            await device.engine.leavingTask?.value

            let sqliteFiles = Self.filesUnder(folder).filter(Self.isMessagesSQLite)
            counts.append(sqliteFiles.count)

            do {
                try await device.engine.signInForDevelopment(name: "ana")
            } catch MessagesError.differentAccount {
                try await device.engine.confirmAccountSwitch()
            }
            if await device.engine.pendingSwitch != nil {
                try await device.engine.confirmAccountSwitch()
            }
            try await eventually("signed in") { await device.probe.account != .signedOut }
        }

        for (index, count) in counts.enumerated() {
            #expect(count == 0, "sign-out \(index + 1) left \(count) sqlite file(s) open")
        }
        try await device.engine.closeForTest()
        await device.probe.stop()
    }

    @Test func closedEnginesAreReleasedWithTheirFilesWhileListened() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "engine-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func makeAndClose(in folder: URL) async throws -> WeakBox {
            let server = FakeServer()
            let device = await TestDevice.make(transport: server, baseURL: ResetProofTests.base, secret: "s", directory: folder)
            try await device.signUp(name: "ana", handle: "ana")
            try await device.engine.closeForTest()
            return WeakBox(device.engine)
        }

        for cycle in 1...5 {
            let folder = root.appending(path: "cycle-\(cycle)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let box = try await makeAndClose(in: folder)
            try await eventually("the engine to go", seconds: 5) { box.engine == nil }
            let files = Self.filesUnder(folder)
            #expect(files.count == 0, "cycle \(cycle) left \(files.count) open file(s)")
        }
    }

    @Test func aListenerEndsWhenItsEngineGoes() async throws {
        let firstEvent = Flag()
        let ended = Flag()

        func makeEngineAndListen() async throws -> (WeakBox, Task<Void, Never>) {
            let server = FakeServer()
            var config = MessagesEngineConfiguration(
                server: .dev, directory: nil, clientHeader: "ios/1/1",
                secrets: InMemorySecretStore(), transport: server, devAuthSecret: "s"
            )
            config.baseURL = ResetProofTests.base
            let engine = MessagesEngine(config)
            let events = engine.events()
            let task = Task {
                for await _ in events { firstEvent.set() }
                ended.set()
            }
            try await eventually("the listener to attach", seconds: 5) { firstEvent.isSet }
            try await engine.closeForTest()
            return (WeakBox(engine), task)
        }

        let (box, task) = try await makeEngineAndListen()
        defer { task.cancel() }
        try await eventually("the engine to go", seconds: 5) { box.engine == nil }
        try await eventually("the listener loop to end", seconds: 5) { ended.isSet }
    }

    @Test func listenersCancelledAtOnceLeaveNoRegistration() async throws {
        let server = FakeServer()
        var config = MessagesEngineConfiguration(
            server: .dev, directory: nil, clientHeader: "ios/1/1",
            secrets: InMemorySecretStore(), transport: server, devAuthSecret: "s"
        )
        config.baseURL = ResetProofTests.base
        let engine = MessagesEngine(config)

        for _ in 0..<500 {
            let events = engine.events()
            let eventsTask = Task { for await _ in events {} }
            eventsTask.cancel()
            _ = engine.events()

            let scans = engine.scans()
            let scansTask = Task { for await _ in scans {} }
            scansTask.cancel()
            _ = engine.scans()

            let accepts = engine.accepts()
            let acceptsTask = Task { for await _ in accepts {} }
            acceptsTask.cancel()
            _ = engine.accepts()
        }

        try await eventually("registrations to go", seconds: 5) {
            let counts = engine.listenerCountsForTest()
            return counts.events == 0 && counts.scans == 0 && counts.accepts == 0
        }
        try await engine.closeForTest()
    }

    @Test func aScanListenerEndsWhenItsEngineGoes() async throws {
        let ended = Flag()

        func makeEngineAndListen() async throws -> (WeakBox, Task<Void, Never>) {
            let server = FakeServer()
            var config = MessagesEngineConfiguration(
                server: .dev, directory: nil, clientHeader: "ios/1/1",
                secrets: InMemorySecretStore(), transport: server, devAuthSecret: "s"
            )
            config.baseURL = ResetProofTests.base
            let engine = MessagesEngine(config)
            let scans = engine.scans()
            let task = Task {
                for await _ in scans {}
                ended.set()
            }
            try await eventually("the scan listener to attach", seconds: 5) { engine.listenerCountsForTest().scans == 1 }
            try await engine.closeForTest()
            return (WeakBox(engine), task)
        }

        let (box, task) = try await makeEngineAndListen()
        defer { task.cancel() }
        try await eventually("the engine to go", seconds: 5) { box.engine == nil }
        try await eventually("the listener loop to end", seconds: 5) { ended.isSet }
    }

    @Test func anAcceptListenerEndsWhenItsEngineGoes() async throws {
        let ended = Flag()

        func makeEngineAndListen() async throws -> (WeakBox, Task<Void, Never>) {
            let server = FakeServer()
            var config = MessagesEngineConfiguration(
                server: .dev, directory: nil, clientHeader: "ios/1/1",
                secrets: InMemorySecretStore(), transport: server, devAuthSecret: "s"
            )
            config.baseURL = ResetProofTests.base
            let engine = MessagesEngine(config)
            let accepts = engine.accepts()
            let task = Task {
                for await _ in accepts {}
                ended.set()
            }
            try await eventually("the accept listener to attach", seconds: 5) { engine.listenerCountsForTest().accepts == 1 }
            try await engine.closeForTest()
            return (WeakBox(engine), task)
        }

        let (box, task) = try await makeEngineAndListen()
        defer { task.cancel() }
        try await eventually("the engine to go", seconds: 5) { box.engine == nil }
        try await eventually("the listener loop to end", seconds: 5) { ended.isSet }
    }

    @Test func aListenerCancelledDuringFanOutLeavesNoRegistration() async throws {
        let server = FakeServer()
        var config = MessagesEngineConfiguration(
            server: .dev, directory: nil, clientHeader: "ios/1/1",
            secrets: InMemorySecretStore(), transport: server, devAuthSecret: "s"
        )
        config.baseURL = ResetProofTests.base
        let engine = MessagesEngine(config)

        var tasks: [Task<Void, Never>] = []
        tasks.reserveCapacity(20)
        for _ in 0..<20 {
            let events = engine.events()
            let task = Task {
                for await _ in events {
                    withUnsafeCurrentTask { $0?.cancel() }
                    break
                }
            }
            tasks.append(task)
        }
        defer { for task in tasks { task.cancel() } }

        await engine.setActive(true)
        for _ in 0..<20 {
            await engine.emitAccount()
        }

        try await eventually("registrations to go", seconds: 5) {
            engine.listenerCountsForTest().events == 0
        }
        for task in tasks { await task.value }
        try await engine.closeForTest()
    }
}
