import Foundation
import MessagesCore
import Synchronization
import Testing

/// The read faults of one test. Every test shares the seams, so `end` takes away only what was set here.
/// Called in a `defer`, not at deinit: Swift may let the handle go right after its last use.
final class ReadFaults: Sendable {
    private let files = Mutex<Set<URL>>([])
    private let items = Mutex<Set<SecretItem>>([])

    /// `count` nil: until cleared.
    func fail(_ url: URL, count: Int? = nil) { failAfter(url, skip: 0, count: count) }

    /// Lets `skip` accesses pass first.
    func failAfter(_ url: URL, skip: Int, count: Int? = nil) {
        files.withLock { _ = $0.insert(url) }
        FileRead.FaultSeam.failAfter(url, skip: skip, count: count)
    }

    func fail(_ item: SecretItem, count: Int? = nil) {
        items.withLock { _ = $0.insert(item) }
        SecretRead.FaultSeam.fail(item, count: count)
    }

    func clear(_ url: URL) { FileRead.FaultSeam.clear(url) }
    func clear(_ item: SecretItem) { SecretRead.FaultSeam.clear(item) }

    func end() {
        for url in files.withLock({ $0 }) { clear(url) }
        for item in items.withLock({ $0 }) { clear(item) }
    }
}

@Suite struct ReadFaultsTests {
    /// Tests run beside each other: one that ends leaves the others' faults in place.
    @Test func aTestThatEndsTakesOnlyItsOwnFaults() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-read-faults-\(UUID().uuidString)")
        let file = folder.appending(path: "mine"), otherFile = folder.appending(path: "other")
        let item = SecretItem.localAccountKey(.random()), otherItem = SecretItem.localAccountKey(.random())
        let secrets = InMemorySecretStore()
        let mine = ReadFaults(), other = ReadFaults()
        defer { mine.end() }
        mine.fail(file)
        mine.fail(item)
        other.fail(otherFile)
        other.fail(otherItem)

        other.end()
        #expect(throws: FileRead.InjectedFaultError.self) { try FileRead.exists(at: file) }
        #expect(throws: SecretRead.InjectedFaultError.self) { try SecretRead.read(item, from: secrets).valueOrAbsent() }
        #expect(try !FileRead.exists(at: otherFile))
        #expect(try SecretRead.read(otherItem, from: secrets).valueOrAbsent() == nil)
    }
}
