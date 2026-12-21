import Foundation
@testable import Messages
import MessagesCore
import Testing

// Frozen copy of PlainShared/CountdownActivity.swift's CountdownActivityAttributes and
// ContentState as of this commit; never edit.
private struct OldCountdownAttributes: Codable, Equatable {
    var c: String
}

private struct OldContentState: Codable, Equatable {
    var e: Double
    var z: Int?
}

private struct OldPushEnvelope: Codable {
    struct APS: Codable {
        var contentState: OldContentState
        var attributes: OldCountdownAttributes?

        enum CodingKeys: String, CodingKey {
            case contentState = "content-state"
            case attributes
        }
    }

    var aps: APS
}

/// Test-only `SecretStore` wrapper that returns wrong-length data for `.countdownTagKey` so we
/// can prove `CountdownTagKey` and push registration fail closed on corrupt secret lengths.
private final class CorruptTagKeyStore: SecretStore, @unchecked Sendable {
    let base: InMemorySecretStore
    private let lock = NSLock()
    private var overrideData: Data?

    init(base: InMemorySecretStore = InMemorySecretStore(process: .app), overrideData: Data?) {
        self.base = base
        self.overrideData = overrideData
    }

    func setOverride(_ data: Data?) {
        lock.withLock { overrideData = data }
    }

    func read(_ item: SecretItem) throws -> Data? {
        if item == .countdownTagKey, let bad = lock.withLock({ overrideData }) {
            return bad
        }
        return try base.read(item)
    }

    func write(_ item: SecretItem, _ value: Data) throws { try base.write(item, value) }
    func delete(_ item: SecretItem) throws { try base.delete(item) }
    func prekeyIDs() throws -> [ID16] { try base.prekeyIDs() }
    func syncedAccountKeyIDs(_ account: ID16) throws -> [Bytes32] { try base.syncedAccountKeyIDs(account) }
    func localAccountKeyAccounts() throws -> [ID16] { try base.localAccountKeyAccounts() }
    func keptAccountKeyIDs(_ account: ID16) throws -> [Bytes32] { try base.keptAccountKeyIDs(account) }
    func resetProofNames() throws -> [ResetProofName] { try base.resetProofNames() }
    func signOutTokenIDs() throws -> [ID16] { try base.signOutTokenIDs() }
    func deleteDeviceItems() throws { try base.deleteDeviceItems() }
}

private func isValidServerTag(_ tag: String) -> Bool {
    guard !tag.isEmpty && tag.count <= 64 else { return false }
    return tag.utf8.allSatisfy { byte in
        (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
            || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
            || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
            || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "-")
    }
}

@Suite(.serialized) struct CountdownPushTests {
    // MARK: SecretItem.countdownTagKey attributes

    @Test func countdownTagKeyMatchesPushSecretStorageClass() throws {
        #expect(SecretItem.countdownTagKey.account == "countdown-tag-key")
        #expect(SecretItem.countdownTagKey.group == .shared)
        #expect(SecretItem.countdownTagKey.accessibility == .afterFirstUnlockThisDeviceOnly)
        #expect(!SecretItem.countdownTagKey.synchronizable)
        #expect(SecretItem.countdownTagKey.group == SecretItem.pushSecret.group)
        #expect(SecretItem.countdownTagKey.accessibility == SecretItem.pushSecret.accessibility)
        #expect(SecretItem.countdownTagKey.synchronizable == SecretItem.pushSecret.synchronizable)

        #if canImport(Security)
        let cfg = KeychainConfiguration(bundlePrefix: "com.example.plain", appGroup: "T.app", sharedGroup: "T.shared")
        let attrs = KeychainAttributes(.countdownTagKey, cfg)
        #expect(attrs.service == "com.example.plain.messages")
        #expect(attrs.account == "countdown-tag-key")
        #expect(attrs.accessGroup == "T.shared")
        #expect(attrs.accessible == .afterFirstUnlockThisDeviceOnly)
        #expect(!attrs.synchronizable)
        #endif

        let store = InMemorySecretStore(process: .app)
        let created = try CountdownTagKey.ensure(in: store)
        #expect(created.count == 32)
        try store.deleteDeviceItems()
        #expect(try store.read(.countdownTagKey) == nil)
    }

    // MARK: Item 8 — CountdownAccountTag

    @Test func accountTagStableDistinctAndServerValid() throws {
        let a = ID16(uuidString: "11111111-2222-4333-8444-555555555555")!
        let b = ID16(uuidString: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")!

        let install1 = InMemorySecretStore(process: .app)
        let install2 = InMemorySecretStore(process: .app)

        let key1 = try CountdownTagKey.ensure(in: install1)
        let key2 = try CountdownTagKey.ensure(in: install2)
        #expect(key1.count == 32 && key2.count == 32 && key1 != key2)

        // One install gives the same tag every time.
        let tagA1 = CountdownAccountTag.make(account: a, key: key1)
        let tagA2 = try #require(CountdownAccountTag.make(account: a, ensuringIn: install1))
        #expect(tagA1 == tagA2)

        // Two installs of one account give different tags.
        let tagAInstall2 = CountdownAccountTag.make(account: a, key: key2)
        #expect(tagA1 != tagAInstall2)

        // Two accounts on one install give different tags.
        let tagB1 = CountdownAccountTag.make(account: b, key: key1)
        #expect(tagA1 != tagB1)

        // Domain prefix is prepended to the account bytes under HMAC-SHA256(key: key1).
        var expectedMsg = Data(CountdownChoices.accountTagDomain.utf8)
        expectedMsg.append(a.bytes)
        let expected = Base64URL.encode(Crypto.hmacSHA256(key: key1, expectedMsg).raw.prefix(CountdownChoices.accountTagBytes))
        #expect(tagA1 == expected)

        for tag in [tagA1, tagAInstall2, tagB1] {
            #expect(tag.count == 22)
            #expect(isValidServerTag(tag))
        }
    }

    @Test func nseAndAppComputeSameTagAndExtensionNeverCreates() throws {
        let account = ID16(uuidString: "11111111-2222-4333-8444-555555555555")!
        let appStore = InMemorySecretStore(process: .app)
        let extStore = appStore.view(as: .appExtension)

        // Extension path on an empty store returns nil and does not create the secret.
        #expect(CountdownTagKey.read(from: extStore) == nil)
        #expect(CountdownAccountTag.make(account: account, readingFrom: extStore) == nil)
        #expect(try appStore.read(.countdownTagKey) == nil)

        // App path creates once; subsequent ensure returns the same 32 bytes.
        let firstKey = try CountdownTagKey.ensure(in: appStore)
        let secondKey = try CountdownTagKey.ensure(in: appStore)
        #expect(firstKey.count == 32 && firstKey == secondKey)

        let appTag = try #require(CountdownAccountTag.make(account: account, ensuringIn: appStore))
        let extKey = try #require(CountdownTagKey.read(from: extStore))
        let extTag = try #require(CountdownAccountTag.make(account: account, readingFrom: extStore))
        #expect(extKey == firstKey)
        #expect(extTag == appTag)
    }

    @Test func unreadableOrWrongLengthSecretFailsClosed() async throws {
        let account = ID16(uuidString: "11111111-2222-4333-8444-555555555555")!

        // Direct helpers: throwing read, throwing write, and wrong-length data all return nil.
        let throwingStore = InMemorySecretStore(process: .app)
        throwingStore.refusesRead = { $0 == .countdownTagKey }
        #expect(CountdownTagKey.read(from: throwingStore) == nil)
        #expect(CountdownAccountTag.make(account: account, readingFrom: throwingStore) == nil)
        #expect(CountdownAccountTag.make(account: account, ensuringIn: throwingStore) == nil)

        let readOnlyWriteFails = InMemorySecretStore(process: .app)
        readOnlyWriteFails.refusesWrite = { $0 == .countdownTagKey }
        #expect(CountdownAccountTag.make(account: account, ensuringIn: readOnlyWriteFails) == nil)

        let shortStore = CorruptTagKeyStore(overrideData: Data(repeating: 0x42, count: 16))
        #expect(CountdownTagKey.read(from: shortStore) == nil)
        #expect(CountdownAccountTag.make(account: account, readingFrom: shortStore) == nil)
        #expect(CountdownAccountTag.make(account: account, ensuringIn: shortStore) == nil)

        // 1. Engine push registration when SecretStore.read throws for .countdownTagKey:
        //    sends neither activity_token nor activity_tag (not .clear), does not crash.
        let server1 = FakeServer()
        let device1 = await TestDevice.make(transport: server1, baseURL: Pair.base, secret: "x")
        try await device1.signUp(name: "ana", handle: "ana")
        device1.secrets.refusesRead = { $0 == .countdownTagKey }

        let pushToken = Data(repeating: 0x07, count: 32)
        let activityToken = Data(repeating: 0x0A, count: 32)
        let activityHex = Hex.encode(activityToken)

        await device1.engine.registerPushToken(pushToken, sandbox: true)
        await device1.engine.registerActivityToken(activityToken)

        try await eventually("both refused-phase push registrations arrive") {
            let regs = await server1.pushRegistrations
            return regs.count >= 2
        }
        let regs1 = await server1.pushRegistrations
        let refusedCount = regs1.count
        for raw in regs1 {
            let body = try Wire.decode(Wire.PushRegistration.self, from: raw)
            #expect(body.activityToken == nil)
            #expect(body.activityTag == nil)
            let json = try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
            #expect(json["activity_token"] == nil)
            #expect(json["activity_tag"] == nil)
        }

        // Once the Keychain is readable again, registration sends both activity_token and activity_tag.
        device1.secrets.refusesRead = nil
        await device1.engine.registerPushToken(pushToken, sandbox: true)
        try await eventually("recovered push registration arrives") {
            let regs = await server1.pushRegistrations
            return regs.count > refusedCount
        }
        let regs1Recovered = await server1.pushRegistrations
        let anaIDStr = await device1.accountID
        let anaID = try #require(ID16(uuidString: anaIDStr))
        let anaKey = try #require(try device1.secrets.read(.countdownTagKey))
        let expectedAnaTag = CountdownAccountTag.make(account: anaID, key: anaKey)
        let newestRaw = try #require(regs1Recovered.last)
        let recoveredBody = try Wire.decode(Wire.PushRegistration.self, from: newestRaw)
        #expect(recoveredBody.activityToken == .set(activityHex))
        #expect(recoveredBody.activityTag == .set(expectedAnaTag))
        for raw in regs1Recovered {
            let body = try Wire.decode(Wire.PushRegistration.self, from: raw)
            #expect(body.activityToken != .clear)
            #expect(body.activityTag != .clear)
            let json = try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
            #expect(!(json["activity_token"] is NSNull))
            #expect(!(json["activity_tag"] is NSNull))
        }

        await device1.engine.setActive(false)
        await device1.probe.stop()

        // 2. Engine push registration when SecretStore.read returns wrong-length data (16 bytes):
        //    sends neither activity_token nor activity_tag (not .clear), does not crash.
        let server2 = FakeServer()
        let corruptSecrets = CorruptTagKeyStore(overrideData: Data(repeating: 0x99, count: 16))
        var config2 = MessagesEngineConfiguration(
            server: .dev, directory: nil, clientHeader: "ios/1/1", secrets: corruptSecrets, transport: server2, devAuthSecret: "x"
        )
        config2.baseURL = Pair.base
        let engine2 = MessagesEngine(config2)
        let probe2 = Probe()
        await probe2.attach(engine2)
        try await engine2.signInForDevelopment(name: "ben")
        try await eventually("ben needs handle") {
            let state = await probe2.account
            if case .needsHandle = state { return true }
            return false
        }
        try await engine2.setHandle("ben")
        try await eventually("ben enrolled") {
            let state = await probe2.account
            return state.isReady
        }

        await engine2.registerPushToken(pushToken, sandbox: true)
        await engine2.registerActivityToken(activityToken)

        let regs2 = await server2.pushRegistrations
        #expect(regs2.count == 2)
        let corruptRaw = regs2[1]
        let corruptBody = try Wire.decode(Wire.PushRegistration.self, from: corruptRaw)
        #expect(corruptBody.activityToken == nil)
        #expect(corruptBody.activityTag == nil)
        let corruptJSON = try #require(try JSONSerialization.jsonObject(with: corruptRaw) as? [String: Any])
        #expect(corruptJSON["activity_token"] == nil)
        #expect(corruptJSON["activity_tag"] == nil)

        await engine2.setActive(false)
        await probe2.stop()
    }

    // MARK: Item 9 — Old-client decode pin

    /// Pins wire compatibility with shipping clients whose attributes only declare `c` and whose
    /// content-state only declares `e` and `z?`. The JSON literals below match Go's golden test
    /// `TestPayloads` in `server/internal/countdowns/countdowns_test.go` byte for byte.
    @Test func oldClientDecodesNewServerPayloads() throws {
        let decoder = JSONDecoder()

        let attrsJSON = #"{"c":"2IjN394M6ZDurAcUIrF4gA","a":"acctTag_0123456789abcd","o":"p"}"#
        let attrs = try decoder.decode(OldCountdownAttributes.self, from: Data(attrsJSON.utf8))
        #expect(attrs == OldCountdownAttributes(c: "2IjN394M6ZDurAcUIrF4gA"))

        let runningStateJSON = #"{"e":1796401200,"z":0,"w":1796400000}"#
        let runningState = try decoder.decode(OldContentState.self, from: Data(runningStateJSON.utf8))
        #expect(runningState == OldContentState(e: 1_796_401_200, z: 0))

        let zeroStateJSON = #"{"e":1796401200,"z":1,"w":1796400000}"#
        let zeroState = try decoder.decode(OldContentState.self, from: Data(zeroStateJSON.utf8))
        #expect(zeroState == OldContentState(e: 1_796_401_200, z: 1))

        let startGolden = #"{"aps":{"timestamp":1796400000,"event":"start","content-state":{"e":1796401200,"z":0,"w":1796400000},"stale-date":1796401200,"attributes-type":"CountdownActivityAttributes","attributes":{"c":"2IjN394M6ZDurAcUIrF4gA","a":"acctTag_0123456789abcd","o":"p"},"alert":{"title":{"loc-key":"COUNTDOWN"},"body":{"loc-key":"COUNTDOWN"}},"input-push-channel":"dHN0LXNyY2gtY2hubA=="}}"#
        let startDecoded = try decoder.decode(OldPushEnvelope.self, from: Data(startGolden.utf8))
        #expect(startDecoded.aps.attributes == OldCountdownAttributes(c: "2IjN394M6ZDurAcUIrF4gA"))
        #expect(startDecoded.aps.contentState == OldContentState(e: 1_796_401_200, z: 0))

        let updateZeroGolden = #"{"aps":{"timestamp":1796400000,"event":"update","content-state":{"e":1796401200,"z":1,"w":1796400000},"stale-date":1796401200}}"#
        let updateZeroDecoded = try decoder.decode(OldPushEnvelope.self, from: Data(updateZeroGolden.utf8))
        #expect(updateZeroDecoded.aps.contentState == OldContentState(e: 1_796_401_200, z: 1))

        let endRunningGolden = #"{"aps":{"timestamp":1796400000,"event":"end","content-state":{"e":1796401200,"z":0,"w":1796400000},"dismissal-date":1796400000}}"#
        let endRunningDecoded = try decoder.decode(OldPushEnvelope.self, from: Data(endRunningGolden.utf8))
        #expect(endRunningDecoded.aps.contentState == OldContentState(e: 1_796_401_200, z: 0))
    }

    // MARK: Item 10 — Engine registration carries activity_tag

    @Test func enginePushRegistrationCarriesActivityTagAndUpdatesOnAccountSwitch() async throws {
        let server = FakeServer()
        let device = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        try await device.signUp(name: "ana", handle: "ana")
        // The handle makes the engine active, so it connects, and the connect registers the push
        // token too when it differs from the last one sent. One registration runs at a time and a
        // call made meanwhile returns at once, its values sent next. A first connect landing
        // between the steps below took a step's turn (regs4.count 3 under load): its work is
        // waited for first (`connectWorks` covers `didConnect`).
        try await eventually("connected, the connect's work done") {
            let connection = await device.probe.connection, works = await device.engine.connectWorks
            return connection == .connected && works == 0
        }

        let anaAccountStr = await device.accountID
        let anaID = try #require(ID16(uuidString: anaAccountStr))

        let pushToken = Data(repeating: 0x07, count: 32)
        let activityToken = Data(repeating: 0x0A, count: 32)
        let activityHex = Hex.encode(activityToken)

        // 1. Plain push token registration before activityToken is read: both keys omitted.
        await device.engine.registerPushToken(pushToken, sandbox: true)
        let regs1 = await server.pushRegistrations
        #expect(regs1.count == 1)
        let body1 = try Wire.decode(Wire.PushRegistration.self, from: regs1[0])
        #expect(body1.activityToken == nil)
        #expect(body1.activityTag == nil)

        // 2. Setting activityToken ensures .countdownTagKey and sends both activity_token and ana's tag.
        await device.engine.registerActivityToken(activityToken)
        let anaKey = try #require(try device.secrets.read(.countdownTagKey))
        #expect(anaKey.count == 32)
        let anaTag = CountdownAccountTag.make(account: anaID, key: anaKey)
        let regs2 = await server.pushRegistrations
        #expect(regs2.count == 2)
        let body2 = try Wire.decode(Wire.PushRegistration.self, from: regs2[1])
        #expect(body2.activityToken == .set(activityHex))
        #expect(body2.activityTag == .set(anaTag))

        // 3. Clearing activityToken sends JSON null (.clear) for both activity_token and activity_tag.
        await device.engine.registerActivityToken(nil)
        let regs3 = await server.pushRegistrations
        #expect(regs3.count == 3)
        let body3 = try Wire.decode(Wire.PushRegistration.self, from: regs3[2])
        #expect(body3.activityToken == .clear)
        #expect(body3.activityTag == .clear)

        // 4. Re-setting activityToken, signing out (which erases .countdownTagKey), and signing
        //    into another account re-registers with a fresh secret and the new account's tag.
        await device.engine.registerActivityToken(activityToken)
        let regs4 = await server.pushRegistrations
        #expect(regs4.count == 4)

        try await device.engine.signOut()
        let leaving = await device.engine.leavingTask
        await leaving?.value
        #expect(try device.secrets.read(.countdownTagKey) == nil)

        try await device.signUp(name: "ben", handle: "ben")
        let benAccountStr = await device.accountID
        let benID = try #require(ID16(uuidString: benAccountStr))

        try await eventually("ben push registration") {
            let regs = await server.pushRegistrations
            return regs.count >= 5
        }
        let benKey = try #require(try device.secrets.read(.countdownTagKey))
        #expect(benKey != anaKey)
        let benTag = CountdownAccountTag.make(account: benID, key: benKey)
        #expect(benTag != anaTag)

        let regs5 = await server.pushRegistrations
        let lastRaw = try #require(regs5.last)
        let body5 = try Wire.decode(Wire.PushRegistration.self, from: lastRaw)
        #expect(body5.activityToken == .set(activityHex))
        #expect(body5.activityTag == .set(benTag))

        await device.engine.setActive(false)
        await device.probe.stop()
    }

    @Test func signOutErasesCountdownTagKeyAndReSignInGetsNewTag() async throws {
        let server = FakeServer()
        let device = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        try await device.signUp(name: "ana", handle: "ana")

        let anaAccountStr = await device.accountID
        let anaID = try #require(ID16(uuidString: anaAccountStr))
        let pushToken = Data(repeating: 0x07, count: 32)
        let activityToken = Data(repeating: 0x0B, count: 32)
        let activityHex = Hex.encode(activityToken)

        await device.engine.registerPushToken(pushToken, sandbox: true)
        await device.engine.registerActivityToken(activityToken)

        let firstKey = try #require(try device.secrets.read(.countdownTagKey))
        let firstTag = CountdownAccountTag.make(account: anaID, key: firstKey)
        let regsBefore = await server.pushRegistrations
        let beforeLast = try #require(regsBefore.last)
        let beforeBody = try Wire.decode(Wire.PushRegistration.self, from: beforeLast)
        #expect(beforeBody.activityToken == .set(activityHex))
        #expect(beforeBody.activityTag == .set(firstTag))

        // Sign Out erases .countdownTagKey (while keeping the account key).
        try await device.engine.signOut()
        let leaving = await device.engine.leavingTask
        await leaving?.value
        try await eventually("signed out") {
            let state = await device.probe.account
            return state == .signedOut
        }
        #expect(try device.secrets.read(.countdownTagKey) == nil)
        #expect(try device.secrets.accountKey(anaID) != nil)

        // Signing back into the SAME account creates a new .countdownTagKey and a different tag.
        let countBeforeSignIn = regsBefore.count
        try await device.engine.signInForDevelopment(name: "ana")
        try await eventually("re-enrolled") {
            let state = await device.probe.account
            return state.isReady
        }
        let sameAccountStr = await device.accountID
        #expect(sameAccountStr == anaAccountStr)
        await device.engine.setActive(true)
        try await eventually("re-registered push") {
            let regs = await server.pushRegistrations
            return regs.count > countBeforeSignIn
        }

        let secondKey = try #require(try device.secrets.read(.countdownTagKey))
        #expect(secondKey.count == 32 && secondKey != firstKey)
        let secondTag = CountdownAccountTag.make(account: anaID, key: secondKey)
        #expect(secondTag != firstTag)

        let regsAfter = await server.pushRegistrations
        let afterLast = try #require(regsAfter.last)
        let afterBody = try Wire.decode(Wire.PushRegistration.self, from: afterLast)
        #expect(afterBody.activityToken == .set(activityHex))
        #expect(afterBody.activityTag == .set(secondTag))

        await device.engine.setActive(false)
        await device.probe.stop()
    }

    /// F5 red pin 4: `.countdownTagKey` is ensured from sign-in / enrollment / adoption on,
    /// regardless of Live Activities settings (never calling `registerActivityToken`).
    @Test func f5_countdownTagKeyCreatedAtSignInWithoutLiveActivities() async throws {
        let server = FakeServer()
        let device = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        try await device.signUp(name: "ana", handle: "ana")

        let keyAtSignUp = try #require(try device.secrets.read(.countdownTagKey))
        #expect(keyAtSignUp.count == 32)
        let tagAtSignUp = await device.engine.countdownAccountTag()
        #expect(tagAtSignUp != nil)
        let nonEmptyAtSignUp = tagAtSignUp?.isEmpty == false
        #expect(nonEmptyAtSignUp == true)

        // Sign out erases the key; signing back in (adopting/re-enrolling) without ever touching
        // Live Activities immediately ensures a fresh 32-byte key and non-nil tag.
        try await device.engine.signOut()
        let leaving = await device.engine.leavingTask
        await leaving?.value
        #expect(try device.secrets.read(.countdownTagKey) == nil)

        try await device.engine.signInForDevelopment(name: "ana")
        try await eventually("re-enrolled without Live Activities") {
            let state = await device.probe.account
            return state.isReady
        }
        let keyAtReSignIn = try #require(try device.secrets.read(.countdownTagKey))
        #expect(keyAtReSignIn.count == 32)
        #expect(keyAtReSignIn != keyAtSignUp)
        let tagAtReSignIn = await device.engine.countdownAccountTag()
        #expect(tagAtReSignIn != nil)
        #expect(tagAtReSignIn != tagAtSignUp)

        await device.engine.setActive(false)
        await device.probe.stop()
    }
}
