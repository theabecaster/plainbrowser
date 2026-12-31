import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A phone whose session is still good and whose device key is gone enrolls as a new device. The
/// server takes that only in a list without the session's own device, however many tries it takes.
@Suite(.serialized) struct EnrollAgainTests {
    static let base = Pair.base
    static let enroll = "POST /v1/devices"
    static let mark = "test.kept"

    /// One phone's folder and Keychain across launches.
    private struct Phone {
        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-enroll-again-\(UUID().uuidString)")

        func launch(
            cloud other: InMemorySecretStore? = nil, _ prepare: (@Sendable (MessagesEngine) async -> Void)? = nil
        ) async -> TestDevice {
            await TestDevice.make(
                transport: server, baseURL: base, secret: "x", secrets: secrets, directory: directory, cloud: other ?? cloud, keyWait: 0.1,
                prepare: prepare
            )
        }

        func devices() async -> Set<ID16> { await server.devicesOf("ana") }
        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    private func quit(_ device: TestDevice) async throws {
        try await device.engine.closeForTest()
        await device.engine.closeStore()
        await device.probe.stop()
    }

    /// Signed up, with something in its store, then closed without its device key. The old device.
    private func phoneWithoutItsKey(_ phone: Phone) async throws -> ID16 {
        let first = await phone.launch()
        try await first.signUp(name: "ana", handle: "ana")
        let store = try #require(await first.engine.store)
        try await store.write { db in try db.setEngineValue(Self.mark, Data([1])) }
        let old = try #require(await first.engine.session?.deviceID.flatMap(ID16.init(uuidString:)))
        #expect(await phone.devices() == [old])
        try await quit(first)
        try phone.secrets.delete(.deviceKey)
        return old
    }

    /// Ready as one new device, with the store it had.
    private func expectReady(_ device: TestDevice, of phone: Phone, not gone: [ID16]) async throws {
        try await eventually("ready again") { await device.probe.account.isReady }
        let now = try #require(await device.engine.session?.deviceID.flatMap(ID16.init(uuidString:)))
        #expect(!gone.contains(now))
        #expect(await phone.devices() == [now], "the list keeps the new device alone")
        #expect(await device.engine.session?.retiringDevices == nil, "nothing is left to retire")
        let store = try #require(await device.engine.store)
        #expect(try await store.read { db in try db.engineValue(Self.mark) } == Data([1]), "the history stayed")
    }

    /// 503: no answer that counts, so the same attempt is sent again. 409: a final refusal, so the
    /// next try is a new device.
    @Test(.timeLimit(.minutes(2)), arguments: [(503, "unavailable"), (409, "version_conflict")])
    func aTryThatDidNotLandIsMadeAgainAfterALaunch(status: Int, code: String) async throws {
        let phone = Phone()
        defer { phone.remove() }
        let old = try await phoneWithoutItsKey(phone)

        let second = await phone.launch()
        await phone.server.refuse(Self.enroll, times: 1, status: status, code: code)
        await second.engine.setActive(true)
        #expect(await phone.server.refusalsLeft(Self.enroll) == 0, "the try was sent")
        #expect(await !second.probe.account.isReady)
        #expect(await phone.devices() == [old])
        try await quit(second)

        let third = await phone.launch()
        await third.engine.setActive(true)
        try await expectReady(third, of: phone, not: [old])
        try await quit(third)
    }

    private static func session(device: String?) -> StoredSession {
        var stored = StoredSession(accountID: "a", handle: nil, memberNumber: 1, createdAtMs: 0, method: "dev")
        stored.deviceID = device
        return stored
    }

    @Test func aDeviceStaysOnlyWhileTheListCanHoldIt() {
        var stored = Self.session(device: "old")
        stored.retireDevice()
        // Sent for list 6, no answer.
        (stored.deviceID, stored.enrollmentKey, stored.enrollmentPrekeys, stored.enrollmentListVersion) = ("sent", "k", [], 6)
        stored.retireDevice()
        // Made, never sent.
        (stored.deviceID, stored.enrollmentKey) = ("unsent", "k")
        stored.retireDevice()
        #expect(stored.retiringDevices?.map(\.id) == ["old", "sent"])
        #expect(stored.deviceID == nil && stored.enrollmentListVersion == nil)

        stored.dropRetired(listVersion: 5) { $0 == "old" }
        #expect(stored.retiringDevices?.map(\.id) == ["old", "sent"], "the list holds one, and the other may still land")
        stored.dropRetired(listVersion: 6) { $0 == "sent" }
        #expect(stored.retiringDevices?.map(\.id) == ["sent"], "it landed and took the old one out")
        stored.dropRetired(listVersion: 6) { _ in false }
        #expect(stored.retiringDevices == nil)
    }

    @Test func theDevicesKeptAreBounded() {
        var stored = Self.session(device: "old")
        stored.retireDevice()
        for n in 1...50 {
            (stored.deviceID, stored.enrollmentKey, stored.enrollmentPrekeys, stored.enrollmentListVersion) = ("try \(n)", "k", [], 6)
            stored.retireDevice()
        }
        #expect(stored.retiringDevices?.count == FixedChoices.messagesRetiringDevices)
        #expect(stored.retiringDevices?.first?.id == "old", "the one the list holds")
        #expect(stored.retiringDevices?.last?.id == "try 50", "the one that may still land")
    }

    /// It landed and its answer was lost; the server shows the list from before and refuses the
    /// second send. The device it took is in the list all the same.
    @Test(.timeLimit(.minutes(2))) func aRefusedSecondSendDoesNotForgetTheFirst() async throws {
        let phone = Phone()
        defer { phone.remove() }
        let old = try await phoneWithoutItsKey(phone)

        let second = await phone.launch()
        await phone.server.rememberList(of: "ana")
        await phone.server.loseAnswer(Self.enroll, times: 1)
        await second.engine.setActive(true)
        let taken = try #require(await second.engine.session?.deviceID.flatMap(ID16.init(uuidString:)))
        #expect(await phone.devices() == [taken])
        await phone.server.restoreList(of: "ana", shown: true)
        await phone.server.refuse(Self.enroll, times: 1, status: 409, code: "idempotency_conflict")
        await second.engine.retrySetup()
        #expect(await phone.server.refusalsLeft(Self.enroll) == 0)
        await phone.server.showRealList(of: "ana")
        try await quit(second)

        let third = await phone.launch()
        await third.engine.setActive(true)
        try await expectReady(third, of: phone, not: [old, taken])
        try await quit(third)
    }

    /// The new key goes missing as well before its first try lands.
    @Test(.timeLimit(.minutes(2))) func aSecondLostKeyStillRetiresTheFirstDevice() async throws {
        let phone = Phone()
        defer { phone.remove() }
        let old = try await phoneWithoutItsKey(phone)

        let second = await phone.launch()
        await phone.server.refuse(Self.enroll, times: 1, status: 503, code: "unavailable")
        await second.engine.setActive(true)
        let tried = try #require(await second.engine.session?.deviceID.flatMap(ID16.init(uuidString:)))
        try await quit(second)
        try phone.secrets.delete(.deviceKey)

        let third = await phone.launch()
        await third.engine.setActive(true)
        try await expectReady(third, of: phone, not: [old, tried])
        try await quit(third)
    }

    /// The device is made before the account key is there: the wait for it must not cost the phone
    /// the id it leaves.
    @Test(.timeLimit(.minutes(2))) func anAccountKeyThatComesLaterFinishesIt() async throws {
        let phone = Phone()
        defer { phone.remove() }
        let old = try await phoneWithoutItsKey(phone)
        let account = try #require(await phone.server.accountID(of: "ana"))
        let key = try #require(try phone.cloud.accountKey(account))

        let late = InMemorySecretStore()
        let second = await phone.launch(cloud: late)
        await second.engine.setActive(true)
        try await eventually("the ask") { await second.probe.setupStep == .keyMissing }
        try late.store(key, account: account)
        try await expectReady(second, of: phone, not: [old])
        try await quit(second)
    }

    /// What the server is asked must be on disk first; and the old device key is written over only
    /// once the id it belongs to is kept, or the next launch would take the store for another's.
    /// `saves`: how many go through first (the old id, the new device, its prekeys).
    @Test(.timeLimit(.minutes(2)), arguments: 0...2) func nothingIsSentThatTheSessionFileDoesNotHold(saves: Int) async throws {
        let phone = Phone()
        defer { phone.remove() }
        let old = try await phoneWithoutItsKey(phone)
        let sent = await phone.server.exact(Self.enroll)

        let second = await phone.launch { await $0.setSessionFileWritesLeft(saves) }
        await second.engine.setActive(true)
        #expect(await second.engine.sessionFileWriteFails, "the save that fails was reached")
        #expect(await phone.server.exact(Self.enroll) == sent, "an enrollment left that the file does not hold")
        if saves == 0 { #expect(try phone.secrets.deviceKey() == nil, "a device key was made that no file names") }
        #expect(await phone.devices() == [old])
        try await quit(second)

        let third = await phone.launch()
        await third.engine.setActive(true)
        try await expectReady(third, of: phone, not: [old])
        try await quit(third)
    }

    /// The Keychain refuses the new key after the old id was set down.
    @Test(.timeLimit(.minutes(2))) func aStopBeforeTheNewKeyIsStoredGoesOn() async throws {
        let phone = Phone()
        defer { phone.remove() }
        let old = try await phoneWithoutItsKey(phone)

        let second = await phone.launch()
        phone.secrets.refusesWrite = { $0 == .deviceKey }
        await second.engine.setActive(true)
        #expect(await !second.probe.account.isReady)
        phone.secrets.refusesWrite = nil
        try await quit(second)

        let third = await phone.launch()
        await third.engine.setActive(true)
        try await expectReady(third, of: phone, not: [old])
        try await quit(third)
    }
}
