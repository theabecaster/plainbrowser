import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Use Another Device on the scripted server: a phone on another Apple Account gets the account key
/// from a signed-in device by a scan, keeps it on this device only, and enrolls. Each test has a
/// time limit, so a wait that never ends fails its test instead of hanging the run.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct NewDeviceJoinTests {
    static let base = URL(string: "https://fake.invalid")!

    /// The engine's own pauses (join polls, enrollment tries), shortened: no check follows one.
    static let shortPause: @Sendable (TimeInterval) async -> Void = { _ in try? await Task.sleep(for: .milliseconds(20)) }

    /// Ana's first phone (its own iCloud Keychain) signed up, and a second phone on another Apple
    /// Account asks for the key. `fast`: the new phone's waits are short.
    func twoPhones(
        _ server: FakeServer, name: String = "ana", fast: Bool = false, enrollRetry: TimeInterval? = nil, directory: URL? = nil
    ) async throws -> (old: TestDevice, new: TestDevice) {
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await old.signUp(name: name, handle: name)
        await old.engine.reportJoinCapable()
        let sleep = fast ? Self.shortPause : nil
        let new = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "s", directory: directory, sleep: sleep, cloud: InMemorySecretStore(), keyWait: 0.1,
            enrollRetry: enrollRetry
        )
        try await new.engine.signInForDevelopment(name: name)
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        return (old, new)
    }

    /// The same two phones, the first with the key. `directory`: the new phone's folder (what waits
    /// for a sign-out is kept there).
    func phoneWithoutTheKey(
        _ server: FakeServer, oldCloud: InMemorySecretStore, newCloud: InMemorySecretStore, directory: URL? = nil
    ) async throws -> (old: TestDevice, new: TestDevice) {
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: oldCloud)
        try await old.signUp(name: "ana", handle: "ana")
        let new = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "s", directory: directory, cloud: newCloud, keyWait: 0.1
        )
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        return (old, new)
    }

    func shownCode(_ device: TestDevice) async throws -> String {
        try await eventually("a code") { if case .code = await device.probe.joinCode { true } else { false } }
        guard case .code(let text, _, _) = await device.probe.joinCode else { throw TimedOut(what: "a code") }
        return text
    }

    @Test func aScanLetsAPhoneOnAnotherAppleAccountIn() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        // Setup's own check may still be on its way; the answer settles on ready.
        try await eventually("a scan can work") {
            await new.engine.refreshJoinAvailability()
            return await new.probe.joinAvailability == .ready
        }

        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        await old.engine.setActive(true)
        await old.engine.refreshLiveJoins()
        try await eventually("the Scan Code row") { await !old.probe.pendingJoins.isEmpty }

        let request = try await old.engine.inspectJoin(text: text)
        #expect(!request.isPad)
        let outcome = try await old.engine.allowJoin(request)
        #expect(outcome == .done)
        try await eventually("the new phone is ready") { await new.probe.account.isReady }

        let account = try #require(ID16(uuidString: await new.accountID))
        #expect(try new.secrets.localAccountKey(account)?.provenance == .joined)
        #expect(try new.secrets.accountKeys(account).isEmpty)
        #expect(await old.probe.account.isReady)
        #expect(await old.probe.sessionEnd == nil)
        #expect(await server.joins.isEmpty)
    }

    /// A send refused outright (429) never reached the new phone, so the next Allow answers as a
    /// first one would.
    @Test func aRefusedAllowThenAnExpiredCodeSaysExpired() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        let request = try await old.engine.inspectJoin(text: text)
        let put = "/v1/account/joins/\(request.joinID)"
        await server.refuse(put, times: 1, status: 429, code: "rate_limited")
        await #expect(throws: (any Error).self) { try await old.engine.allowJoin(request) }
        await server.expireJoins()
        await #expect(throws: JoinRefusal.expired) { try await old.engine.allowJoin(request) }
    }

    /// Allow sent the key and the wait ran out: never "did not finish" with a code to scan, as the
    /// new phone may still be setting up.
    @Test func noWordBeforeTheWaitEndsIsUnconfirmed() async throws {
        let server = FakeServer()
        let clock = TestClock()
        // The engine's pauses move the test clock; the real 2 ms only lets the other phone run
        // between polls. No check follows it.
        let sleep: @Sendable (TimeInterval) async -> Void = { seconds in
            clock.advance(seconds)
            try? await Task.sleep(for: .milliseconds(2))
        }
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", sleep: sleep, now: { clock.now }, cloud: InMemorySecretStore())
        try await old.signUp(name: "ana", handle: "ana")
        await old.engine.reportJoinCapable()
        let new = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore(), keyWait: 0.1)
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        let request = try await old.engine.inspectJoin(text: text)
        // It neither takes the answer nor gives up. The key is matched against the path alone: one
        // naming the method never fails it.
        await server.fail("/v1/account/joins/mine/blob", times: 100_000)
        #expect(try await old.engine.allowJoin(request) == .unconfirmed)
        try await eventually("the new phone was refused") { await server.failures["/v1/account/joins/mine/blob"].map { $0 < 100_000 } == true }
        #expect(!(await new.probe.account.isReady))
    }

    @Test func aForgedAnswerNeverSetsUpAndAFreshCodeShows() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await old.engine.setActive(true)
        try await eventually("the stream") { await old.probe.connection == .connected }
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        await server.forgeJoinBlob()
        let request = try await old.engine.inspectJoin(text: text)
        let outcome = try await old.engine.allowJoin(request)
        #expect(outcome == .notFinished)
        try await eventually("a new code that says it did not work") {
            if case .code(let t, _, true) = await new.probe.joinCode { t != text } else { false }
        }
        let account = try #require(ID16(uuidString: await new.accountID))
        #expect(try new.secrets.localAccountKey(account) == nil)
        #expect(await !new.probe.account.isReady)
    }

    @Test func refusals() async throws {
        let server = FakeServer()
        let cloud = InMemorySecretStore()
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: cloud)
        try await old.signUp(name: "ana", handle: "ana")
        // On the same Apple Account: the key arrives, it enrolls.
        let old2 = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: cloud)
        try await old2.engine.signInForDevelopment(name: "ana")
        try await eventually("the iPad ready") { await old2.probe.account.isReady }
        let new = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore(), keyWait: 0.1)
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s")
        try await ben.signUp(name: "ben", handle: "ben")

        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        await #expect(throws: JoinRefusal.otherAccount) { try await ben.engine.inspectJoin(text: text) }
        await #expect(throws: JoinRefusal.failed) { try await old.engine.inspectJoin(text: "https://plainbrowser.com/@ana") }
        let first = try await old.engine.inspectJoin(text: text)
        let second = try await old2.engine.inspectJoin(text: text)
        #expect(try await old.engine.allowJoin(first) == .done)
        // The new phone enrolled, so its code is gone (the server says 409 only between the two
        // answers).
        await #expect(throws: JoinRefusal.expired) { try await old2.engine.allowJoin(second) }
        await #expect(throws: JoinRefusal.expired) { try await old2.engine.inspectJoin(text: text) }
    }

    @Test func anExpiredCodeIsRefused() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        await server.expireJoins()
        await #expect(throws: JoinRefusal.expired) { try await old.engine.inspectJoin(text: text) }
    }

    /// A list read before a new code was shown and delivered after the stream told of it never
    /// takes the code's row away; nor does one read before a code ended bring its row back.
    @Test func anOlderListOfCodesNeverUndoesTheStream() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await old.engine.setActive(true)
        try await eventually("the stream") { await old.probe.connection == .connected }
        let live = "/v1/account/joins/live"

        await server.holdAnswers(live)
        let early = Task { await old.engine.refreshLiveJoins() }
        try await eventually("a list on its way") { await server.answersWaiting(live) > 0 }
        await new.engine.startJoinCode(isPad: true)
        _ = try await shownCode(new)
        try await eventually("the row on the old phone") { await old.probe.pendingJoins.first?.isPad == true }
        await server.releaseAnswers(live)
        await early.value
        let pendingIsPad = await old.engine.joins.pending.values.first?.isPad
        #expect(pendingIsPad == true)

        await server.holdAnswers(live)
        let late = Task { await old.engine.refreshLiveJoins() }
        try await eventually("a list on its way") { await server.answersWaiting(live) > 0 }
        await new.engine.stopJoinCode()
        try await eventually("the row goes") { await old.probe.pendingJoins.isEmpty }
        await server.releaseAnswers(live)
        await late.value
        #expect(await old.engine.joins.pending.isEmpty)
    }

    /// Two reads overlap (the screen opening, a reconnect), and the older answer lands last.
    @Test func anOlderReadOfTheListNeverUndoesANewerOne() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await old.engine.setActive(true)
        try await eventually("the stream") { await old.probe.connection == .connected }
        await server.fail("/v1/events", times: 1000)
        await server.dropStreams()
        let live = "/v1/account/joins/live"
        await server.holdAnswers(live)
        let older = Task { await old.engine.refreshLiveJoins() }
        try await eventually("the older read on its way") { await server.answersWaiting(live) > 0 }
        await server.stopHoldingAnswers(live)
        await new.engine.startJoinCode(isPad: true)
        _ = try await shownCode(new)
        await old.engine.refreshLiveJoins()
        try await eventually("the row from the newer read") { await old.probe.pendingJoins.first?.isPad == true }
        await server.releaseAnswers(live)
        await older.value
        let pendingIsPad = await old.engine.joins.pending.values.first?.isPad
        #expect(pendingIsPad == true)
    }

    /// iCloud Keychain still holds a retired key too (in an older build's single item as well), and
    /// a settings change is unsent.
    @Test func signOutLeftoversUseTheKeyTheyWereMadeUnder() async throws {
        let server = FakeServer()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: cloud)
        try await phone.signUp(name: "ana", handle: "ana")
        let account = try #require(ID16(uuidString: await phone.accountID))
        let head = try #require(await server.headAccountKey(account))
        let current = try #require(try cloud.accountKey(account, signing: head))
        let retired = AccountKey()
        try cloud.write(.syncedAccountKey(account, retired.publicKey), retired.signing.seed)
        try cloud.write(.accountKey(account), retired.signing.seed)
        #expect(try phone.secrets.localAccountKey(account) == nil)
        for path in ["/v1/account/settings", "/v1/auth", "/v1/devices"] { await server.fail(path, times: 1000) }
        try await phone.engine.setReadReceipts(false)
        try await phone.engine.signOut()
        try await eventually("signed out") { await phone.probe.account == .signedOut }
        for path in ["/v1/account/settings", "/v1/auth", "/v1/devices"] { await server.fail(path, times: 0) }
        await phone.engine.retryPendingSignOut()
        let pending = try await phone.engine.readPendingSignOutIDs()
        #expect(pending.isEmpty)
        let blob = try #require(await server.settings["ana"]?.blob)
        guard case .plaintext(let json) = AccountData.Keys(current, account: account).openSettings(blob) else {
            Issue.record("the change went up under a retired key")
            return
        }
        #expect(MessagesEngine.settingsJSON(json)["read_receipts"] as? Bool == false)
    }

    /// The lifetime counts from when the read went out, so the row never outlives the code.
    @Test func aSlowListOfCodesNeverStretchesACodesLife() async throws {
        let server = FakeServer()
        let clock = TestClock()
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", now: { clock.now }, cloud: InMemorySecretStore())
        try await old.signUp(name: "ana", handle: "ana")
        await old.engine.reportJoinCapable()
        let new = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore(), keyWait: 0.1)
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        try await eventually("the stream") { await old.probe.connection == .connected }
        await new.engine.startJoinCode(isPad: true)
        _ = try await shownCode(new)
        // The stream's row first: its event landing while the list is on its way makes the read go
        // out again, after the clock moved.
        try await eventually("the stream's row") { await !old.engine.joins.pending.isEmpty }
        let live = "/v1/account/joins/live"
        await server.holdAnswers(live)
        let read = Task { await old.engine.refreshLiveJoins() }
        try await eventually("the list on its way") { await server.answersWaiting(live) > 0 }
        clock.advance(590)
        await server.releaseAnswers(live)
        await read.value
        let row = try #require(await old.engine.joins.pending.values.first)
        let left = row.expiresAt.timeIntervalSince1970 - TimeInterval(clock.now) / 1000
        #expect(left <= 15, "the row outlives its code by the answer's delay")
    }

    /// Its phone went away without cancelling, and the server's sweep says nothing.
    @Test func anExpiredCodesRowGoesByItself() async throws {
        let server = FakeServer()
        let (old, _) = try await twoPhones(server)
        let event = try Wire.decode(Wire.JoinEvent.self, from: Data(#"{"join_id":"AAECAwQFBgcICQoLDA0ODw","kind":2,"expires_in_s":1}"#.utf8))
        await old.engine.noteJoinEvent(event)
        // Read at once: its second may be over before a look sees it on a busy Mac.
        let pendingIsPad = await old.engine.joins.pending.values.first?.isPad
        #expect(pendingIsPad == true)
        try await eventually("the row gone at its expiry") { await old.engine.joins.pending.isEmpty }
    }

    /// The sign-out's pass reads the list with its token first; the key that signs it reaches
    /// iCloud Keychain, and the phone keeps no copy.
    @Test func startFreshAnsweredAfterSignOutIsSettledByTheSignOut() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-settle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let (oldCloud, newCloud) = (InMemorySecretStore(), InMemorySecretStore())
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: oldCloud, newCloud: newCloud, directory: directory)
        let account = try #require(ID16(uuidString: await new.accountID))
        let replace = "/v1/account/identity/replace"
        await server.holdAnswers(replace)
        let fresh = Task { try? await new.engine.replaceAccountKey() }
        try await eventually("the server took it") { await server.answersWaiting(replace) > 0 }
        try await new.engine.signOut()
        await server.releaseAnswers(replace)
        await fresh.value
        await new.engine.leavingTask?.value
        #expect(try new.secrets.localAccountKey(account) == nil)
        #expect(try new.secrets.read(.pendingAccountKey(account)) == nil)
        let synced = try #require(try newCloud.accountKey(account))
        #expect(synced != (try oldCloud.accountKey(account)))
    }

    /// Never lost with the phone's last copy.
    @Test func aLostStartFreshAnswerIsSettledBeforeSignOutEnds() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-settle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let (oldCloud, newCloud) = (InMemorySecretStore(), InMemorySecretStore())
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: oldCloud, newCloud: newCloud, directory: directory)
        let account = try #require(ID16(uuidString: await new.accountID))
        let replaced = try #require(await server.headAccountKey(account))
        let oldKey = try #require(try oldCloud.accountKey(account, signing: replaced))
        await server.loseAnswer("/v1/account/identity/replace", times: 1)
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        try newCloud.write(.accountKey(account), oldKey.signing.seed)
        try await new.engine.signOut()
        await new.engine.leavingTask?.value
        let synced = try #require(try newCloud.accountKey(account), "the account's key was lost")
        #expect(synced != (try oldCloud.accountKey(account)))
        #expect(try newCloud.read(.accountKey(account)) == synced.signing.seed, "older builds still find the retired key")
        #expect(try new.secrets.localAccountKey(account) == nil)
        #expect(try new.secrets.read(.pendingAccountKey(account)) == nil)
    }

    /// The server says the account is gone (404) when the sign-out reads its list. Nothing proves
    /// the key spent, so it stays on this phone.
    @Test func aGoneAccountTheServerClaimsNeverCostsTheKey() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-gone-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let newCloud = InMemorySecretStore()
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: InMemorySecretStore(), newCloud: newCloud, directory: directory)
        let account = try #require(ID16(uuidString: await new.accountID))
        await server.loseAnswer("/v1/account/identity/replace", times: 1)
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        let taken = try #require(try new.secrets.pendingAccountKey(account)).key
        #expect(await server.headAccountKey(account) == taken.publicKey)
        await server.refuse("GET /v1/accounts/\(account.uuidString)/devices", times: 1, status: 404, code: "not_found")
        try await new.engine.signOut()
        await new.engine.leavingTask?.value
        #expect(try new.secrets.localAccountKey(account)?.key == taken, "a 404 cost the account its only key")

        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("ready with the kept key") { await new.probe.account.isReady }
        #expect(try newCloud.accountKey(account, signing: taken.publicKey) != nil)
    }

    /// Refused as retired (another phone started fresh since), and the new key's own Start Fresh
    /// fails too: the refused key stays until a new one lands.
    @Test func aRefusedKeyStaysUntilTheNewOneLands() async throws {
        let server = FakeServer()
        let (_, first) = try await phoneWithoutTheKey(server, oldCloud: InMemorySecretStore(), newCloud: InMemorySecretStore())
        let account = try #require(ID16(uuidString: await first.accountID))
        await server.loseAnswer("/v1/account/identity/replace", times: 1)
        await #expect(throws: (any Error).self) { try await first.engine.replaceAccountKey() }
        let refused = try #require(try first.secrets.pendingAccountKey(account)).key

        let second = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore(), keyWait: 0.1)
        try await second.engine.signInForDevelopment(name: "ana")
        try await eventually("the second ask") { await second.probe.setupStep == .keyMissing }
        try await second.engine.replaceAccountKey()
        let body = Data(#"{"error":"session_invalid","message":"","reason":"device_replaced"}"#.utf8)
        await first.engine.handleSessionError(APIError.http(status: 401, code: "session_invalid", body: body, retryAfter: nil))
        try await eventually("sign in again") { await first.probe.account == .signInAgain }
        try await first.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask again") { await first.probe.setupStep == .keyMissing }

        let replace = "/v1/account/identity/replace"
        let sent = await server.exact("POST \(replace)")
        await server.refuse(replace, times: 2, status: 400, code: "bad_signature")
        await #expect(throws: (any Error).self) { try await first.engine.replaceAccountKey() }
        #expect(await server.exact("POST \(replace)") == sent + 2, "no new key after the proven refusal")
        #expect(try first.secrets.localAccountKey(account)?.key == refused, "the refused key went before a new one landed")

        try await first.engine.replaceAccountKey()
        try await eventually("ready") { await first.probe.account.isReady }
        let landed = try #require(await server.headAccountKey(account))
        #expect(landed != refused.publicKey)
        #expect(try first.secrets.localAccountKey(account)?.key.publicKey == landed, "the refused key outlived the new one")
        // The lists that showed it retired are the server's word, so the refused key is kept apart,
        // never dropped.
        #expect(try first.secrets.keptAccountKey(account, signing: refused.publicKey) == refused, "the refused key went on the server's lists")
    }

    /// Start Fresh's answer is lost, then the server shows no list: a first key made over the one
    /// sent would cost it.
    @Test func aHiddenListNeverStartsAnAccountOverAPendingKey() async throws {
        let server = FakeServer()
        let newCloud = InMemorySecretStore()
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: InMemorySecretStore(), newCloud: newCloud)
        let account = try #require(ID16(uuidString: await new.accountID))
        await server.loseAnswer("/v1/account/identity/replace", times: 1)
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        let taken = try #require(try new.secrets.pendingAccountKey(account)).key
        let firsts = await server.exact("POST /v1/account/identity")
        await server.hideList(of: "ana")
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        await new.engine.retrySetup()
        #expect(await server.exact("POST /v1/account/identity") == firsts, "a first key over a pending one")
        #expect(try newCloud.accountKeys(account).allSatisfy { $0.publicKey == taken.publicKey })
        #expect(try new.secrets.pendingAccountKey(account)?.key == taken)

        await server.showRealList(of: "ana")
        await new.engine.retrySetup()
        try await eventually("ready with the key the server took") { await new.probe.account.isReady }
        #expect(await server.headAccountKey(account) == taken.publicKey)
    }

    /// The older builds' item on this Apple Account moves off the key it replaced, so an older
    /// build signing in finds the key that serves.
    @Test func aRecoveredStartFreshMovesOlderBuildsToTheNewKey() async throws {
        let server = FakeServer()
        let (oldCloud, newCloud) = (InMemorySecretStore(), InMemorySecretStore())
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: oldCloud, newCloud: newCloud)
        let account = try #require(ID16(uuidString: await new.accountID))
        let replaced = try #require(await server.headAccountKey(account))
        let oldKey = try #require(try oldCloud.accountKey(account, signing: replaced))
        await server.loseAnswer("/v1/account/identity/replace", times: 1)
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        let pending = try #require(try new.secrets.read(.pendingAccountKey(account)))
        try newCloud.write(.accountKey(account), oldKey.signing.seed)
        await new.engine.setActive(true)
        try await eventually("ready with the new key") { await new.probe.account.isReady }
        #expect(try newCloud.read(.accountKey(account)) == pending, "older builds still find the retired key")
        #expect(try newCloud.accountKey(account, signing: replaced) == nil, "the retired key stays in iCloud Keychain")
    }

    /// Start Fresh's answer is lost and the sign-out cannot read its list on disk (a folder at
    /// `signouts.json`): Sign Out defers with `.loading`, remembers its intent and keeps the
    /// session and pending key. Once the blocker clears, it completes with one server sign-out and
    /// the key survives.
    @Test func anUnsettledKeyOutlivesASignOutThatCouldNotBeKept() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-unkept-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let newCloud = InMemorySecretStore()
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: InMemorySecretStore(), newCloud: newCloud, directory: directory)
        let accountIDString = await new.accountID
        let account = try #require(ID16(uuidString: accountIDString))
        await server.loseAnswer("/v1/account/identity/replace", times: 1)
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        let pending = try #require(try new.secrets.read(.pendingAccountKey(account)))
        let sessionURL = directory.appending(path: "session.json")
        let blocker = directory.appending(path: "signouts.json")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: blocker.appending(path: "x"))
        try await new.engine.signOut()

        try await eventually("probe shows loading after deferred Sign Out") {
            let probeState = await new.probe.account
            return probeState == .loading
        }
        let engineDeferred = await new.engine.accountState
        let probeDeferred = await new.probe.account
        let intentDeferred = await new.engine.cachedPendingSignOutIntent
        let signOutsBefore = await server.exact("POST /v1/auth/sign-out")
        #expect(engineDeferred == .loading)
        #expect(probeDeferred == .loading)
        #expect(intentDeferred != nil)
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(try new.secrets.read(.pendingAccountKey(account)) == pending, "the account's only key went with the deferred sign-out")
        #expect(signOutsBefore == 0)

        try FileManager.default.removeItem(at: blocker)
        await new.engine.setActive(true)
        try await eventually("signed out after removing signouts.json blocker") {
            let engineState = await new.engine.accountState
            let probeState = await new.probe.account
            return engineState == .signedOut && probeState == .signedOut
        }
        let leaving = await new.engine.leavingTask
        await leaving?.value
        let signOutTask = await new.engine.signOutTask
        await signOutTask?.value
        try await eventually("server sign-out completed") {
            let signOuts = await server.exact("POST /v1/auth/sign-out")
            let pendingIDs: [ID16]
            do {
                pendingIDs = try await new.engine.readPendingSignOutIDs()
            } catch {
                return false
            }
            return signOuts == 1 && pendingIDs.isEmpty
        }
        let signOutsAfter = await server.exact("POST /v1/auth/sign-out")
        #expect(signOutsAfter == 1)
        let pendingAfter = try new.secrets.read(.pendingAccountKey(account))
        let cloudAfter = try newCloud.accountKey(account)?.signing.seed
        #expect(pendingAfter == pending || cloudAfter == pending, "the account's only key went with the sign-out")

        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("ready with the kept key") {
            let ready = await new.probe.account.isReady
            return ready
        }
        #expect(try newCloud.accountKey(account)?.signing.seed == pending)
    }

    /// Sign Out was offline, and the kept session ended before the phone was back: nothing can say
    /// whether the key serves, so it stays on this phone.
    @Test func anUnsettledKeySurvivesAnEndedSessionUntilTheNextSignIn() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-unsettled-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let (oldCloud, newCloud) = (InMemorySecretStore(), InMemorySecretStore())
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: oldCloud, newCloud: newCloud, directory: directory)
        let account = try #require(ID16(uuidString: await new.accountID))
        await server.loseAnswer("/v1/account/identity/replace", times: 1)
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        await server.fail("/v1/", times: 1000)
        try await new.engine.signOut()
        await new.engine.leavingTask?.value
        await server.expireSessions(of: "ana")
        await server.fail("/v1/", times: 0)
        await new.engine.retryPendingSignOut()
        let kept = try #require(try new.secrets.localAccountKey(account), "the account's only key was dropped")
        #expect(try newCloud.accountKey(account) == nil)

        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("ready with the kept key") { await new.probe.account.isReady }
        #expect(try newCloud.accountKey(account) == kept.key)
        #expect(try new.secrets.read(.pendingAccountKey(account)) == nil)
    }

    /// Another phone on the same iCloud Keychain started fresh again meanwhile.
    @Test func aLateListAfterStartFreshNeverOverwritesANewerKey() async throws {
        let server = FakeServer()
        let shared = InMemorySecretStore()
        let (_, first) = try await phoneWithoutTheKey(server, oldCloud: InMemorySecretStore(), newCloud: shared)
        let second = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: shared, keyWait: 0.1)
        try await second.engine.signInForDevelopment(name: "ana")
        try await eventually("the second ask") { await second.probe.setupStep == .keyMissing }
        let account = try #require(ID16(uuidString: await first.accountID))
        let (replace, list) = ("/v1/account/identity/replace", "/v1/accounts/")
        await server.holdAnswers(replace)
        let late = Task { try? await first.engine.replaceAccountKey() }
        try await eventually("the first replacement taken") { await server.answersWaiting(replace) > 0 }
        await server.holdAnswers(list)
        await server.releaseAnswers(replace)
        try await eventually("the first list read on its way") { await server.answersWaiting(list) > 0 }
        await server.stopHoldingAnswers(list)
        try await second.engine.replaceAccountKey()
        let newer = try #require(try second.secrets.localAccountKey(account)).key
        await server.releaseAnswers(list)
        await late.value
        // The late key is written beside the newer one: a phone that reads the server's list picks
        // the newer.
        #expect(try shared.accountKey(account, signing: newer.publicKey) == newer)
        #expect(await server.headAccountKey(account) == newer.publicKey)
    }

    /// The new key lives only in the pending item. The next sign-in sets up with it (a new device
    /// id), and syncs it.
    @Test func anUnsettledKeyAfterAJoinedKeyStillSetsUpTheNextSignIn() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-unsettled-j-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let newCloud = InMemorySecretStore()
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await old.signUp(name: "ana", handle: "ana")
        await old.engine.reportJoinCapable()
        let new = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "s", directory: directory, sleep: Self.shortPause,
            cloud: newCloud, keyWait: 0.1
        )
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        let account = try #require(ID16(uuidString: await new.accountID))
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        await server.fail("/v1/devices", times: 1000)
        let allowing = Task { try? await old.engine.allowJoin(try await old.engine.inspectJoin(text: text)) }
        defer { allowing.cancel() }
        try await eventually("the joined key kept, unenrolled") {
            await new.probe.joinCode == .idle && (try? new.secrets.localAccountKey(account))?.provenance == .joined
        }
        // Until the next sign-in: the join's last try may still be on its way, and must not set the
        // phone up meanwhile.
        await server.loseAnswer("/v1/account/identity/replace", times: 1)
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        let pending = try #require(try new.secrets.read(.pendingAccountKey(account)))
        await server.fail("/v1/", times: 1000)
        try await new.engine.signOut()
        await new.engine.leavingTask?.value
        await server.expireSessions(of: "ana")
        await server.fail("/v1/", times: 0)
        await new.engine.retryPendingSignOut()
        #expect(try new.secrets.read(.pendingAccountKey(account)) == pending, "the only copy of the account's key went")
        await server.fail("/v1/devices", times: 0)

        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("ready with the kept key") { await new.probe.account.isReady }
        #expect(try newCloud.accountKey(account)?.signing.seed == pending)
        #expect(try new.secrets.read(.pendingAccountKey(account)) == nil)
    }

    /// A scan brought the key and its checkpoint, then the server shows a list older than the
    /// checkpoint: nothing enrolls on it and setup asks again, but the phone keeps the key, as a
    /// replay proves nothing against it. The same key from iCloud Keychain is held to the
    /// checkpoint too.
    @Test func aJoinedKeysCheckpointHoldsHoweverTheKeyComes() async throws {
        let server = FakeServer()
        let (oldCloud, newCloud) = (InMemorySecretStore(), InMemorySecretStore())
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: oldCloud)
        try await old.signUp(name: "ana", handle: "ana")
        await old.engine.reportJoinCapable()
        await server.rememberList(of: "ana")
        let iPad = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: oldCloud)
        try await iPad.engine.signInForDevelopment(name: "ana")
        try await eventually("the iPad ready") { await iPad.probe.account.isReady }
        let new = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "s", sleep: Self.shortPause, cloud: newCloud, keyWait: 0.1, enrollRetry: 0.05
        )
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        let account = try #require(ID16(uuidString: await new.accountID))
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        await server.fail("/v1/devices", times: 100_000)
        let allowing = Task { try? await old.engine.allowJoin(try await old.engine.inspectJoin(text: text)) }
        defer { allowing.cancel() }
        try await eventually("the joined key kept, unenrolled") {
            await new.probe.joinCode == .idle && (try? new.secrets.localAccountKey(account))?.provenance == .joined
        }
        let joined = try #require(try new.secrets.localAccountKey(account)).key
        await server.restoreList(of: "ana", shown: true)
        await new.engine.setActive(true)
        try await eventually("the ask again") { await new.probe.setupStep == .keyMissing }
        #expect(try new.secrets.localAccountKey(account)?.key == joined, "a replayed list cost the phone the key the scan brought")

        // Once two tries began after the key came, every later enrollment came from a try that read
        // the older list (the tries run one at a time).
        let devices = "GET /v1/accounts/\(account.uuidString)/devices"
        let reads = await server.count(devices)
        try newCloud.store(joined, account: account)
        try await eventually("tries with the key from iCloud") { await server.count(devices) >= reads + 2 }
        let enrollments = await server.exact("POST /v1/devices")
        try await eventually("two more tries") { await server.count(devices) >= reads + 4 }
        #expect(await server.exact("POST /v1/devices") == enrollments, "tried to enroll on a list older than the checkpoint")
        #expect(await !new.probe.account.isReady)

        // Two tries, each to its end, so no try still holds the iCloud copy.
        try newCloud.forgetRetiredAccountKey(joined.publicKey, account: account)
        // `store` filled the older builds' item too (it was empty).
        try newCloud.delete(.accountKey(account))
        await new.engine.retrySetup()
        await new.engine.retrySetup()
        #expect(await !new.probe.account.isReady)
        await server.showRealList(of: "ana")
        await server.fail("/v1/devices", times: 0)
        await new.engine.retrySetup()
        try await eventually("ready with the key the scan brought") { await new.probe.account.isReady }
        #expect(try newCloud.accountKey(account, signing: joined.publicKey) == nil, "set up with the iCloud copy, not the phone's own")
        #expect(try new.secrets.localAccountKey(account)?.key == joined)
    }

    /// The server shows no list at all.
    @Test func aHiddenListNeverStartsANewIdentityAfterAScan() async throws {
        let server = FakeServer()
        let newCloud = InMemorySecretStore()
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await old.signUp(name: "ana", handle: "ana")
        await old.engine.reportJoinCapable()
        let new = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "s", sleep: Self.shortPause, cloud: newCloud, keyWait: 0.1, enrollRetry: 0.05
        )
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        let account = try #require(ID16(uuidString: await new.accountID))
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        await server.fail("/v1/devices", times: 100_000)
        let allowing = Task { try? await old.engine.allowJoin(try await old.engine.inspectJoin(text: text)) }
        defer { allowing.cancel() }
        try await eventually("the joined key kept, unenrolled") {
            await new.probe.joinCode == .idle && (try? new.secrets.localAccountKey(account))?.provenance == .joined
        }
        try newCloud.store(try #require(try new.secrets.localAccountKey(account)).key, account: account)
        let identities = await server.exact("POST /v1/account/identity") // Ana's sign-up
        await server.hideList(of: "ana")
        let devices = "GET /v1/accounts/\(account.uuidString)/devices"
        let reads = await server.count(devices)
        await new.engine.setActive(true)
        try await eventually("tries with no list") { await server.count(devices) >= reads + 3 }
        #expect(await server.exact("POST /v1/account/identity") == identities, "signed a first list for an account a scan proved has one")
        #expect(await !new.probe.account.isReady)
    }

    /// The enrollment landed but its answer is lost, and the server shows a list it made up under
    /// another account key with this phone's entry in it.
    @Test func aMadeUpListWithThisPhonesEntryIsNeverTakenAfterAScan() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server, fast: true, enrollRetry: 0.05)
        let account = try #require(ID16(uuidString: await new.accountID))
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        let enroll = "POST /v1/devices"
        await server.hold("/v1/devices")
        await server.loseAnswer("/v1/devices", times: 1)
        let allowing = Task { try? await old.engine.allowJoin(try await old.engine.inspectJoin(text: text)) }
        defer { allowing.cancel() }
        try await eventually("the enrollment sent") { await server.waitingCount("/v1/devices") > 0 }
        let deviceID = try #require(await new.engine.session?.deviceID.flatMap(ID16.init(uuidString:)))
        let deviceKey = try #require(try new.secrets.deviceKey()).publicKey
        let stranger = AccountKey()
        let madeUp = try SignedDeviceList(
            signing: DeviceListBuilder.first(account: account, accountKey: stranger.publicKey, device: (deviceID, deviceKey), nowMs: 1),
            with: stranger
        )
        let json = try #require(try JSONSerialization.jsonObject(with: Wire.encode(Wire.SignedList(madeUp))) as? [String: Any])
        await server.showList(of: "ana", json)
        let devices = "GET /v1/accounts/\(account.uuidString)/devices"
        let reads = await server.count(devices)
        await server.release("/v1/devices")
        try await eventually("tries on the made-up list") { await server.count(devices) >= reads + 3 }
        #expect(await server.exact(enroll) >= 1)
        #expect(await !new.probe.account.isReady, "took a list signed by a key it never held")
        #expect(try new.secrets.localAccountKey(account)?.provenance == .joined, "dropped the key the scan brought")
    }

    /// The list names the key this phone made with a stranger's device. A successor would vouch for
    /// that device.
    @Test func aListWhoseSignatureFailsIsNeverBuiltOn() async throws {
        let server = FakeServer()
        let oldCloud = InMemorySecretStore()
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: oldCloud)
        try await old.signUp(name: "ana", handle: "ana")
        let new = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "s", sleep: Self.shortPause, cloud: InMemorySecretStore(), keyWait: 0.1, enrollRetry: 0.05
        )
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        let account = try #require(ID16(uuidString: await new.accountID))
        let head = try #require(await server.headAccountKey(account))
        let current = try #require(try oldCloud.accountKey(account, signing: head))
        let stranger = (device: ID16.random(), key: DeviceKey().publicKey)
        let wellFormed = try SignedDeviceList(
            signing: DeviceListBuilder.first(account: account, accountKey: current.publicKey, device: (stranger.device, stranger.key), nowMs: 1),
            with: current
        )
        var badSignature = wellFormed.sig
        badSignature[badSignature.startIndex] ^= 1
        let forged = try SignedDeviceList(dl: wellFormed.dl, sig: badSignature)
        #expect(!forged.isSignedByOwnKey)
        let json = try #require(try JSONSerialization.jsonObject(with: Wire.encode(Wire.SignedList(forged))) as? [String: Any])
        await server.showList(of: "ana", json)
        try new.secrets.storeMade(current, replacing: AccountKey().publicKey, account: account)
        let devices = "GET /v1/accounts/\(account.uuidString)/devices"
        let (reads, enrollments) = (await server.count(devices), await server.exact("POST /v1/devices"))
        // Two tries, each to its end (a refused list stops setup until the next look).
        await new.engine.retrySetup()
        await new.engine.retrySetup()
        #expect(await server.count(devices) >= reads + 2)
        #expect(await server.exact("POST /v1/devices") == enrollments, "signed a successor to a list whose signature fails")
        #expect(await !new.probe.account.isReady)
    }

    /// The server takes the new key, but the list read right after is the older one. The new key is
    /// the account's: it stays, and the next look sets the phone up with it.
    @Test func aReplayedListAfterStartFreshKeepsTheNewKey() async throws {
        let server = FakeServer()
        let newCloud = InMemorySecretStore()
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await old.signUp(name: "ana", handle: "ana")
        await old.engine.reportJoinCapable()
        let new = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "s", sleep: Self.shortPause, cloud: newCloud, keyWait: 0.1
        )
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        let account = try #require(ID16(uuidString: await new.accountID))
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        await server.fail("/v1/devices", times: 1000)
        let allowing = Task { try? await old.engine.allowJoin(try await old.engine.inspectJoin(text: text)) }
        defer { allowing.cancel() }
        try await eventually("the joined key kept, unenrolled") {
            await new.probe.joinCode == .idle && (try? new.secrets.localAccountKey(account))?.provenance == .joined
        }
        await server.rememberList(of: "ana")
        await server.restoreList(of: "ana", shown: true)
        let replaces = await server.exact("POST /v1/account/identity/replace")
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        #expect(await server.exact("POST /v1/account/identity/replace") == replaces + 1)
        let head = try #require(await server.headAccountKey(account))
        #expect(try new.secrets.pendingAccountKey(account)?.key.publicKey == head, "the account's only copy of its key went")

        await server.showRealList(of: "ana")
        await server.fail("/v1/devices", times: 0)
        await new.engine.retrySetup()
        try await eventually("ready with the new key") { await new.probe.account.isReady }
        #expect(try newCloud.accountKey(account, signing: head) != nil)
    }

    /// The server shows the list from before and refuses the key sent again as retired
    /// (`bad_signature`), with nothing signed to show it: the phone keeps the account's only copy.
    @Test func aRefusalWithoutProofNeverCostsStartFreshsKey() async throws {
        let server = FakeServer()
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: InMemorySecretStore(), newCloud: InMemorySecretStore())
        let account = try #require(ID16(uuidString: await new.accountID))
        await server.rememberList(of: "ana")
        await server.loseAnswer("/v1/account/identity/replace", times: 1)
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        let taken = try #require(try new.secrets.pendingAccountKey(account)).key
        #expect(await server.headAccountKey(account) == taken.publicKey)

        await server.restoreList(of: "ana", shown: true)
        await server.refuse("/v1/account/identity/replace", times: 1, status: 400, code: "bad_signature")
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        #expect(try new.secrets.pendingAccountKey(account)?.key == taken, "an unsigned refusal cost the account its key")

        await server.showRealList(of: "ana")
        await new.engine.retrySetup()
        try await eventually("ready with the key the server took") { await new.probe.account.isReady }
        #expect(await server.headAccountKey(account) == taken.publicKey)
    }

    /// The answer times out while the server still runs it, and Sign Out reads the list before it
    /// lands. Promoting the key that signs the list must keep the newer one, which then becomes the
    /// account's.
    @Test func aSecondStartFreshLandingDuringSignOutKeepsItsKey() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-inflight2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let (oldCloud, newCloud) = (InMemorySecretStore(), InMemorySecretStore())
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: oldCloud, newCloud: newCloud, directory: directory)
        let account = try #require(ID16(uuidString: await new.accountID))
        // Kept here as one this phone made: an earlier Start Fresh whose copy never reached this
        // phone's iCloud Keychain.
        let head = try #require(await server.headAccountKey(account))
        let current = try #require(try oldCloud.accountKey(account, signing: head))
        try new.secrets.storeMade(current, replacing: AccountKey().publicKey, account: account)
        let replace = "/v1/account/identity/replace", signOut = "/v1/auth/sign-out"
        await server.deferRequests(replace)
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        let pending = try #require(try new.secrets.read(.pendingAccountKey(account)))
        await server.hold(signOut)
        try await new.engine.signOut()
        try await eventually("the sign-out on its way") { await server.waitingCount(signOut) > 0 }
        await server.commitDeferred()
        #expect(await server.headAccountKey(account)?.raw == (try AccountKey(seed: pending)).publicKey.raw)
        await server.release(signOut)
        await new.engine.leavingTask?.value
        #expect(try new.secrets.read(.pendingAccountKey(account)) == pending, "the account's only key went with the sign-out")

        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("ready with the kept key") { await new.probe.account.isReady }
        // The key it replaced may stay there too, retired; the list picks the one that signs it.
        #expect(try newCloud.accountKey(account, signing: AccountKey(seed: pending).publicKey) != nil)
    }

    /// The limit holds back only the next code.
    @Test func aLimitOnNewCodesStillLetsTheCodeOnScreenBeAnswered() async throws {
        let server = FakeServer()
        let clock = TestClock()
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await old.signUp(name: "ana", handle: "ana")
        await old.engine.reportJoinCapable()
        // Short pauses, but a wait for the limit is long: the code must be answered meanwhile.
        let new = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "s",
            sleep: { @Sendable seconds in
                var left = seconds >= 30 ? 30_000 : 1
                while left > 0, !Task.isCancelled {
                    await Self.shortPause(seconds)
                    left -= 1
                }
            },
            now: { clock.now }, cloud: InMemorySecretStore(), keyWait: 0.1
        )
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        await server.refuse("POST /v1/account/joins", times: 1000, status: 429, code: "rate_limited")
        // Due for renewal (30 s before the end of its 600), still valid on the server.
        clock.advance(575)
        try await eventually("the limit") { if case .tooManyCodes = await new.probe.joinCode { true } else { false } }
        let allowing = Task { try? await old.engine.allowJoin(try await old.engine.inspectJoin(text: text)) }
        defer { allowing.cancel() }
        try await eventually("ready by the code on screen") { await new.probe.account.isReady }
    }

    @Test func aFailedRenewalStillLetsTheCodeOnScreenBeAnswered() async throws {
        let server = FakeServer()
        let clock = TestClock()
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await old.signUp(name: "ana", handle: "ana")
        await old.engine.reportJoinCapable()
        let new = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "s", sleep: Self.shortPause, now: { clock.now }, cloud: InMemorySecretStore(),
            keyWait: 0.1
        )
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        let registered = await server.exact("POST /v1/account/joins")
        await server.refuse("POST /v1/account/joins", times: 1000, status: 500, code: "internal")
        // Due for renewal (30 s before the end of its 600), still valid on the server.
        clock.advance(575)
        try await eventually("a renewal tried") { await server.exact("POST /v1/account/joins") > registered }
        if case .code(let shown, _, _) = await new.probe.joinCode {
            #expect(shown == text)
        } else {
            Issue.record("the code on screen went while still valid")
        }
        let allowing = Task { try? await old.engine.allowJoin(try await old.engine.inspectJoin(text: text)) }
        defer { allowing.cancel() }
        try await eventually("ready by the code on screen") { await new.probe.account.isReady }
    }

    /// Its life counts from when the request went out, so the phone renews it before the server
    /// ends it.
    @Test func aSlowRegistrationNeverStretchesTheCodesLife() async throws {
        let server = FakeServer()
        let clock = TestClock()
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await old.signUp(name: "ana", handle: "ana")
        await old.engine.reportJoinCapable()
        let new = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "s", sleep: Self.shortPause, now: { clock.now }, cloud: InMemorySecretStore(),
            keyWait: 0.1
        )
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        await server.holdAnswers("/v1/account/joins")
        await new.engine.startJoinCode(isPad: false)
        try await eventually("the code on its way") { await server.answersWaiting("/v1/account/joins") > 0 }
        let sent = clock.now
        clock.advance(40)
        await server.stopHoldingAnswers("/v1/account/joins")
        await server.releaseAnswers("/v1/account/joins")
        _ = try await shownCode(new)
        let code = try #require(await new.engine.joins.active.first)
        #expect(code.expiresAtMs <= sent + 600_000 + 2_000, "the code outlives the server's")
    }

    /// As far as an Int goes: the phone must not trap on it, and the old phone's row lives no
    /// longer either.
    @Test func aCodesLifeTheServerStretchesIsHeldToTenMinutes() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await old.engine.setActive(true)
        try await eventually("the stream") { await old.probe.connection == .connected }
        // The largest number the wire carries (2^53 - 1, wire §3): a larger one is refused whole.
        await server.stateJoinLife(9_007_199_254_740_991)
        let before = await new.engine.nowMs
        await new.engine.startJoinCode(isPad: false)
        _ = try await shownCode(new)
        let code = try #require(await new.engine.joins.active.first)
        #expect(code.expiresAtMs <= before + 600_000 + 2_000, "the code outlives the protocol's 10 minutes")
        try await eventually("the Scan Code row") { await !old.probe.pendingJoins.isEmpty }
        let row = try #require(await old.probe.pendingJoins.first)
        #expect(row.expiresAt <= Date().addingTimeInterval(601), "the row outlives the protocol's 10 minutes")
    }

    @Test func startFreshReportsThatThePhoneScans() async throws {
        let server = FakeServer()
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: InMemorySecretStore(), newCloud: InMemorySecretStore())
        let reports = await server.exact("PUT /v1/devices/me/joins")
        try await new.engine.replaceAccountKey()
        #expect(await server.exact("PUT /v1/devices/me/joins") == reports + 1)
    }

    /// It waits on the server and opens once the list reads again; nobody scans again.
    @Test func aDeliveredAnswerOutlastsAListReadThatFails() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server, fast: true)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        let blob = "/v1/account/joins/mine/blob"
        await server.hold(blob)
        let allowing = Task { try? await old.engine.allowJoin(try await old.engine.inspectJoin(text: text)) }
        defer { allowing.cancel() }
        try await eventually("the answer delivered") { await server.count("PUT /v1/account/joins/") > 0 }
        await server.refuse("GET /v1/accounts/", times: 1000, status: 503, code: "unavailable")
        let polls = await server.count(blob)
        await server.release(blob)
        try await eventually("looked again") { await server.count(blob) >= polls + 2 }
        await server.refuse("GET /v1/accounts/", times: 0, status: 503, code: "unavailable")
        try await eventually("ready") { await new.probe.account.isReady }
        #expect(await server.count("DELETE /v1/account/joins/") == 0, "the answer was dropped")
    }

    /// It times out on the phone while the server still runs it, and Sign Out reads the list before
    /// it lands.
    @Test func aStartFreshLandingDuringSignOutKeepsItsKey() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-inflight-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let newCloud = InMemorySecretStore()
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: InMemorySecretStore(), newCloud: newCloud, directory: directory)
        let account = try #require(ID16(uuidString: await new.accountID))
        let replace = "/v1/account/identity/replace", signOut = "/v1/auth/sign-out"
        await server.deferRequests(replace)
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        let pending = try #require(try new.secrets.read(.pendingAccountKey(account)))
        await server.hold(signOut)
        try await new.engine.signOut()
        try await eventually("the sign-out on its way") { await server.waitingCount(signOut) > 0 }
        await server.commitDeferred()
        #expect(await server.headAccountKey(account)?.raw == (try AccountKey(seed: pending)).publicKey.raw)
        await server.release(signOut)
        await new.engine.leavingTask?.value
        #expect(try new.secrets.read(.pendingAccountKey(account)) == pending, "the account's only key went with the sign-out")

        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("ready with the kept key") { await new.probe.account.isReady }
        #expect(try newCloud.accountKey(account)?.signing.seed == pending)
        #expect(try new.secrets.read(.pendingAccountKey(account)) == nil)
    }

    /// Another phone's Start Fresh retired that key: sent again, it would be refused for good.
    @Test func aRetiredPendingKeyIsNeverSentAgain() async throws {
        let server = FakeServer()
        let (_, first) = try await phoneWithoutTheKey(server, oldCloud: InMemorySecretStore(), newCloud: InMemorySecretStore())
        let account = try #require(ID16(uuidString: await first.accountID))
        await server.loseAnswer("/v1/account/identity/replace", times: 1)
        await #expect(throws: (any Error).self) { try await first.engine.replaceAccountKey() }
        let retired = try #require(try first.secrets.read(.pendingAccountKey(account)))
        #expect(await server.headAccountKey(account).map(\.raw) == (try AccountKey(seed: retired)).publicKey.raw)

        let second = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore(), keyWait: 0.1)
        try await second.engine.signInForDevelopment(name: "ana")
        try await eventually("the second ask") { await second.probe.setupStep == .keyMissing }
        try await second.engine.replaceAccountKey()
        let body = Data(#"{"error":"session_invalid","message":"","reason":"device_replaced"}"#.utf8)
        await first.engine.handleSessionError(APIError.http(status: 401, code: "session_invalid", body: body, retryAfter: nil))
        try await eventually("sign in again") { await first.probe.account == .signInAgain }

        try await first.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask again") { await first.probe.setupStep == .keyMissing }
        try await first.engine.replaceAccountKey()
        try await eventually("ready") { await first.probe.account.isReady }
        let made = try #require(try first.secrets.localAccountKey(account)).key
        #expect(made.signing.seed != retired)
        #expect(await server.headAccountKey(account) == made.publicKey)
    }

    /// Another phone on the same iCloud Keychain started fresh again meanwhile.
    @Test func aLateStartFreshAnswerNeverOverwritesANewerKey() async throws {
        let server = FakeServer()
        let shared = InMemorySecretStore()
        let (_, first) = try await phoneWithoutTheKey(server, oldCloud: InMemorySecretStore(), newCloud: shared)
        let second = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: shared, keyWait: 0.1)
        try await second.engine.signInForDevelopment(name: "ana")
        try await eventually("the second ask") { await second.probe.setupStep == .keyMissing }
        let account = try #require(ID16(uuidString: await first.accountID))
        let replace = "/v1/account/identity/replace"
        await server.holdAnswers(replace)
        let late = Task { try? await first.engine.replaceAccountKey() }
        try await eventually("the first replacement taken") { await server.answersWaiting(replace) > 0 }
        await server.stopHoldingAnswers(replace)
        try await second.engine.replaceAccountKey()
        let newer = try #require(try second.secrets.localAccountKey(account)).key
        await server.releaseAnswers(replace)
        await late.value
        #expect(try shared.accountKey(account, signing: newer.publicKey) == newer)
        #expect(await server.headAccountKey(account) == newer.publicKey)
    }

    @Test func aCodeShownWhileTheStreamWasDownComesBack() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await old.engine.setActive(true)
        try await eventually("the stream") { await old.probe.connection == .connected }
        let connects = await server.streamConnects
        await server.fail("/v1/events", times: 1000)
        await server.dropStreams()
        try await eventually("a reconnect refused") { (await server.failures["/v1/events"] ?? 0) < 1000 }
        await new.engine.startJoinCode(isPad: true)
        _ = try await shownCode(new)
        #expect(await old.probe.pendingJoins.isEmpty)
        await server.fail("/v1/events", times: 0)
        try await eventually("the stream again") { await server.streamConnects > connects }
        try await eventually("the row on the old phone") { await old.probe.pendingJoins.first?.isPad == true }
    }

    @Test func cancelEndsTheCodeAndTheRowGoes() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await old.engine.setActive(true)
        try await eventually("the stream") { await old.probe.connection == .connected }
        await new.engine.startJoinCode(isPad: true)
        _ = try await shownCode(new)
        try await eventually("the row on the old phone") { await old.probe.pendingJoins.first?.isPad == true }
        await new.engine.stopJoinCode()
        #expect(await server.joins.isEmpty)
        try await eventually("the row goes") { await old.probe.pendingJoins.isEmpty }
        #expect(await new.probe.joinCode == .idle)
    }

    @Test func offlineWhileTheCodeIsRegisteredThenItShows() async throws {
        let server = FakeServer()
        let (_, new) = try await twoPhones(server)
        await server.fail("/v1/account/joins", times: 1)
        await new.engine.startJoinCode(isPad: false)
        try await eventually("offline") { await new.probe.joinCodes.contains(.offline) }
        _ = try await shownCode(new)
    }

    @Test func aDeviceThatCannotScanSaysUpdate() async throws {
        let server = FakeServer()
        await server.ignoreJoinCapability()
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await old.signUp(name: "ana", handle: "ana")
        let new = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore(), keyWait: 0.1)
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        try await eventually("update") {
            await new.engine.refreshJoinAvailability()
            return await new.probe.joinAvailability == .update
        }
    }

    @Test func signOutOfAJoinedPhoneForgetsTheKey() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        _ = try await old.engine.allowJoin(try await old.engine.inspectJoin(text: text))
        try await eventually("ready") { await new.probe.account.isReady }
        let account = try #require(ID16(uuidString: await new.accountID))
        #expect(await new.engine.holdsJoinedKey())
        try await new.engine.signOut()
        try await eventually("the joined key forgotten") { (try? new.secrets.read(.localAccountKey(account))) == nil }
    }

    /// "Too many" with a wait below zero, or past any limit: the app never traps on the number.
    @Test func aServersWaitIsHeldToARange() async throws {
        let server = FakeServer()
        let (_, new) = try await twoPhones(server, fast: true)
        await server.refuse("POST /v1/account/joins", times: 1, status: 429, code: "rate_limited", retryAfter: -1)
        await new.engine.startJoinCode(isPad: false)
        try await eventually("too many codes") {
            if case .tooManyCodes = await new.probe.joinCode { true } else { false }
        }
        await new.engine.stopJoinCode()
        let body = Data(#"{"error":"rate_limited","retry_after_s":1e300}"#.utf8)
        let response = try #require(HTTPURLResponse(url: Self.base, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "nan"]))
        guard case .http(_, _, _, let huge) = MessagesAPI.error(status: 429, data: body, response: response) else { return }
        #expect(huge == FixedChoices.messagesRetryAfterRange.upperBound)
        guard case .http(_, _, _, let none) = MessagesAPI.error(status: 429, data: Data(), response: response) else { return }
        #expect(none == nil)
        guard case .http(_, _, _, let below) = MessagesAPI.error(status: 429, data: Data(#"{"error":"rate_limited","retry_after_s":-1}"#.utf8), response: response) else { return }
        #expect(below == 0)
    }

    /// The refusal speaks only for the resend: the first send may have landed.
    @Test func aRefusalAfterALostAnswerNeverCostsTheKey() async throws {
        let server = FakeServer()
        let (oldCloud, newCloud) = (InMemorySecretStore(), InMemorySecretStore())
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: oldCloud, newCloud: newCloud)
        let account = try #require(ID16(uuidString: await new.accountID))
        let replace = "/v1/account/identity/replace"
        await server.rememberList(of: "ana")
        await server.loseAnswer(replace, times: 1)
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        let taken = try #require(try new.secrets.pendingAccountKey(account)).key
        #expect(await server.headAccountKey(account) == taken.publicKey)

        await server.restoreList(of: "ana", shown: true)
        await server.takeRetiredLists()
        await server.refuse(replace, times: 1, status: 409, code: "bad_version")
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        try newCloud.write(.accountKey(account), try #require(try oldCloud.read(.accountKey(account))))
        await new.engine.setActive(true)
        try await eventually("ready on the older list") { await new.probe.account.isReady }
        #expect(try new.secrets.keptAccountKey(account, signing: taken.publicKey) == taken, "a refused resend cost the key")
    }

    /// A refusal is the server's word too, so the key is kept apart, and serves again when the
    /// server shows its list.
    @Test func aRefusalTheServerMakesUpNeverCostsTheKey() async throws {
        let server = FakeServer()
        let (oldCloud, newCloud) = (InMemorySecretStore(), InMemorySecretStore())
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: oldCloud, newCloud: newCloud)
        let account = try #require(ID16(uuidString: await new.accountID))
        await server.rememberList(of: "ana")
        await server.takeAndRefuse("POST /v1/account/identity/replace", status: 409, code: "bad_version")
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        let taken = try #require(try new.secrets.pendingAccountKey(account)).key
        #expect(await server.headAccountKey(account) == taken.publicKey)

        await server.restoreList(of: "ana", shown: true)
        await server.takeRetiredLists()
        try newCloud.write(.accountKey(account), try #require(try oldCloud.read(.accountKey(account))))
        await new.engine.setActive(true)
        try await eventually("ready on the older list") { await new.probe.account.isReady }
        #expect(try new.secrets.keptAccountKey(account, signing: taken.publicKey) == taken, "a made-up refusal cost the key")
    }

    /// Which send lands is unknown, and a replay of its first list must never retire the newer key
    /// in iCloud Keychain.
    @Test func aResendOnAnotherListNamesNoReplacedKey() async throws {
        let server = FakeServer()
        let (_, first) = try await phoneWithoutTheKey(server, oldCloud: InMemorySecretStore(), newCloud: InMemorySecretStore())
        let account = try #require(ID16(uuidString: await first.accountID))
        let replace = "/v1/account/identity/replace"
        let ended = Data(#"{"error":"session_invalid","message":"","reason":"device_replaced"}"#.utf8)
        await server.loseAnswer(replace, times: 1)
        await #expect(throws: (any Error).self) { try await first.engine.replaceAccountKey() }
        let a = try #require(try first.secrets.pendingAccountKey(account)).key

        let second = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore(), keyWait: 0.1)
        try await second.engine.signInForDevelopment(name: "ana")
        try await eventually("the second ask") { await second.probe.setupStep == .keyMissing }
        try await second.engine.replaceAccountKey()
        let b = try #require(await server.headAccountKey(account))
        await first.engine.handleSessionError(APIError.http(status: 401, code: "session_invalid", body: ended, retryAfter: nil))
        try await eventually("sign in again") { await first.probe.account == .signInAgain }
        try await first.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask again") { await first.probe.setupStep == .keyMissing }
        await server.deferRequests(replace)
        await #expect(throws: (any Error).self) { try await first.engine.replaceAccountKey() }
        let pending = try #require(try first.secrets.pendingAccountKey(account))
        #expect(pending.key == a)
        #expect(pending.replaces != b, "a replay of A's first list would retire B")
    }

    /// Which send landed is still unknown, so the yes retires no key in iCloud Keychain: B, which
    /// reached it meanwhile, stays.
    @Test func aResendsYesRetiresNoNewerKey() async throws {
        try await resendsYes(olderBuild: false)
    }

    /// An older build kept no record of the list the key was sent on: unknown is the same as
    /// another list.
    @Test func anOlderBuildsResendsYesRetiresNoNewerKey() async throws {
        try await resendsYes(olderBuild: true)
    }

    private func resendsYes(olderBuild: Bool) async throws {
        let server = FakeServer()
        let firstCloud = InMemorySecretStore()
        let (_, first) = try await phoneWithoutTheKey(server, oldCloud: InMemorySecretStore(), newCloud: firstCloud)
        let account = try #require(ID16(uuidString: await first.accountID))
        let replace = "/v1/account/identity/replace"
        let ended = Data(#"{"error":"session_invalid","message":"","reason":"device_replaced"}"#.utf8)
        await server.loseAnswer(replace, times: 1)
        await #expect(throws: (any Error).self) { try await first.engine.replaceAccountKey() }
        let a = try #require(try first.secrets.pendingAccountKey(account)).key
        if olderBuild { try first.secrets.delete(.pendingReplacedKey(account)) }

        let secondCloud = InMemorySecretStore()
        let second = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: secondCloud, keyWait: 0.1)
        try await second.engine.signInForDevelopment(name: "ana")
        try await eventually("the second ask") { await second.probe.setupStep == .keyMissing }
        try await second.engine.replaceAccountKey()
        let b = try #require(await server.headAccountKey(account))
        let bSeed = try #require(try secondCloud.read(.syncedAccountKey(account, b)))
        await first.engine.handleSessionError(APIError.http(status: 401, code: "session_invalid", body: ended, retryAfter: nil))
        try await eventually("sign in again") { await first.probe.account == .signInAgain }
        try await first.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask again") { await first.probe.setupStep == .keyMissing }

        await server.takeRetiredLists()
        await server.holdAnswers(replace)
        let resend = Task { try await first.engine.replaceAccountKey() }
        try await eventually("the resend taken") { await server.answersWaiting(replace) > 0 }
        try firstCloud.write(.syncedAccountKey(account, b), bSeed)
        await server.releaseAnswers(replace)
        try await resend.value
        #expect(await server.headAccountKey(account) == a.publicKey)
        #expect(try firstCloud.read(.syncedAccountKey(account, a.publicKey)) != nil, "the key that landed did not sync")
        #expect(try firstCloud.read(.syncedAccountKey(account, b)) == bSeed, "a resend's yes retired B in iCloud Keychain")
    }

    /// Two keys the server may hold (each answer lost), each shown retired by another phone's Start
    /// Fresh: the first is kept apart when this phone's own copy takes the second.
    @Test func aKeyTheServerMayHoldIsKeptApartAndServesAgain() async throws {
        let server = FakeServer()
        let (_, first) = try await phoneWithoutTheKey(server, oldCloud: InMemorySecretStore(), newCloud: InMemorySecretStore())
        let account = try #require(ID16(uuidString: await first.accountID))
        let replace = "/v1/account/identity/replace"
        let ended = Data(#"{"error":"session_invalid","message":"","reason":"device_replaced"}"#.utf8)
        // A: taken, its answer lost.
        await server.loseAnswer(replace, times: 1)
        await #expect(throws: (any Error).self) { try await first.engine.replaceAccountKey() }
        let a = try #require(try first.secrets.pendingAccountKey(account)).key
        await server.rememberList(of: "ana")

        // A is now retired.
        let second = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore(), keyWait: 0.1)
        try await second.engine.signInForDevelopment(name: "ana")
        try await eventually("the second ask") { await second.probe.setupStep == .keyMissing }
        try await second.engine.replaceAccountKey()
        await first.engine.handleSessionError(APIError.http(status: 401, code: "session_invalid", body: ended, retryAfter: nil))
        try await eventually("sign in again") { await first.probe.account == .signInAgain }
        try await first.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask again") { await first.probe.setupStep == .keyMissing }
        // A's resend is refused as retired; B, a new key, is taken with its answer lost.
        await server.loseAnswer(replace, times: 1)
        await server.refuse(replace, times: 1, status: 400, code: "bad_signature")
        await #expect(throws: (any Error).self) { try await first.engine.replaceAccountKey() }
        let b = try #require(try first.secrets.pendingAccountKey(account)).key
        #expect(b != a)
        #expect(try first.secrets.localAccountKey(account)?.key == a)

        // B is retired too, and its resend refused: this phone's own copy takes B, so A is kept
        // apart first. The next key lands.
        await second.engine.handleSessionError(APIError.http(status: 401, code: "session_invalid", body: ended, retryAfter: nil))
        try await eventually("the second signs in again") { await second.probe.account == .signInAgain }
        try await second.engine.signInForDevelopment(name: "ana")
        try await eventually("the second ask again") { await second.probe.setupStep == .keyMissing }
        try await second.engine.replaceAccountKey()
        await first.engine.handleSessionError(APIError.http(status: 401, code: "session_invalid", body: ended, retryAfter: nil))
        try await eventually("sign in a third time") { await first.probe.account == .signInAgain }
        try await first.engine.signInForDevelopment(name: "ana")
        try await eventually("the third ask") { await first.probe.setupStep == .keyMissing }
        try await first.engine.replaceAccountKey()
        try await eventually("ready") { await first.probe.account.isReady }
        #expect(try first.secrets.keptAccountKey(account, signing: a.publicKey) == a, "A was written over on the server's lists")

        try await first.engine.signOut()
        await first.engine.leavingTask?.value
        await server.restoreList(of: "ana", shown: true)
        await server.takeRetiredLists()
        try await first.engine.signInForDevelopment(name: "ana")
        try await eventually("ready with A") { await first.probe.account.isReady }
        #expect(try first.secrets.localAccountKey(account)?.key == a)
    }

    /// No list decides the sealed records: they go all the same.
    @Test func aHiddenListKeepsAJoinedPhonesLeftovers() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-hidden-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let (old, new) = try await twoPhones(server, directory: directory)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        _ = try await old.engine.allowJoin(try await old.engine.inspectJoin(text: text))
        try await eventually("ready") { await new.probe.account.isReady }
        await old.engine.setActive(false)
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await ben.signUp(name: "ben", handle: "ben")
        await new.engine.setActive(true)
        try await eventually("the stream") { await new.probe.connection == .connected }
        await server.fail("/v1/history", times: 1000)
        let ana = try await ben.engine.lookUp(handle: "ana")
        let chat = try await ben.engine.openConversation(withAccount: ana.id)
        _ = await ben.send("hi", in: chat)
        try await eventually("waiting to go up") { await Self.unsent(new) > 0 }

        for path in ["/v1/account/settings", "/v1/devices", "/v1/auth"] { await server.fail(path, times: 1000) }
        try await new.engine.signOut()
        await new.engine.leavingTask?.value
        for path in ["/v1/history", "/v1/account/settings", "/v1/devices", "/v1/auth"] { await server.fail(path, times: 0) }
        await server.hideList(of: "ana")
        await new.engine.retryPendingSignOut()
        #expect(await server.history["ana"]?.isEmpty == false, "a hidden list cost the history")
        let pendingAfterHidden = try await new.engine.readPendingSignOutIDs()
        #expect(pendingAfterHidden.isEmpty)
    }

    /// Try Again hears "used" or "gone", which after a lost answer means the key went: it says the
    /// phone is set up, never to scan a new code.
    @Test func allowAgainAfterALostAnswerSaysSetUp() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        let request = try await old.engine.inspectJoin(text: text)
        await server.loseAnswer("/v1/account/joins/\(request.joinID)", times: 1)
        await #expect(throws: JoinRefusal.offline) { try await old.engine.allowJoin(request) }
        try await eventually("the new phone ready") { await new.probe.account.isReady }
        #expect(try await old.engine.allowJoin(request) == .done)
    }

    /// As the first Allow would have said, not "may still be setting up" after the two-minute wait.
    @Test func aCodeClosedBetweenTwoAllowsSaysItStopped() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await old.engine.setActive(true)
        try await eventually("the stream") { await old.probe.connection == .connected }
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        let request = try await old.engine.inspectJoin(text: text)
        await server.fail("/v1/account/joins/mine/blob", times: 100_000)
        await server.loseAnswer("/v1/account/joins/\(request.joinID)", times: 1)
        await #expect(throws: JoinRefusal.offline) { try await old.engine.allowJoin(request) }
        try await eventually("the new phone was refused") { await server.failures["/v1/account/joins/mine/blob"].map { $0 < 100_000 } == true }
        let heard = await old.engine.joins.pendingChanges
        await new.engine.stopJoinCode()
        try await eventually("the close heard") { await old.engine.joins.pendingChanges > heard }
        #expect(try await old.engine.allowJoin(request) == .stopped)
    }

    /// Not that it failed: a failed phone shows a new code, this one shows none.
    @Test func aCodeClosedAfterAllowSaysItStopped() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await old.engine.setActive(true)
        try await eventually("the stream") { await old.probe.connection == .connected }
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        let request = try await old.engine.inspectJoin(text: text)
        await server.fail("/v1/account/joins/mine/blob", times: 100_000)
        let allowing = Task { try await old.engine.allowJoin(request) }
        try await eventually("the answer sent") { await server.count("PUT /v1/account/joins/") > 0 }
        try await eventually("the new phone was refused") { await server.failures["/v1/account/joins/mine/blob"].map { $0 < 100_000 } == true }
        await new.engine.stopJoinCode()
        #expect(try await allowing.value == .stopped)
    }

    /// The code's registration waited for the enrollment under way: it makes no device key over the
    /// enrolled one and asks for no code.
    @Test func aCodeOpenedAsTheKeyArrivesKeepsTheEnrolledDeviceKey() async throws {
        let server = FakeServer()
        let (oldCloud, newCloud) = (InMemorySecretStore(), InMemorySecretStore())
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: oldCloud, newCloud: newCloud)
        let account = try #require(ID16(uuidString: await new.accountID))
        let enroll = "/v1/devices"
        await server.holdAnswers(enroll)
        try newCloud.write(.accountKey(account), try #require(try oldCloud.read(.accountKey(account))))
        try await eventually("the enrollment taken, its answer on its way") { await server.answersWaiting(enroll) > 0 }
        let enrolled = try #require(try new.secrets.deviceKey()).publicKey
        await new.engine.startJoinCode(isPad: false)
        // The registration starts and waits for the enrollment. Nothing reports that wait, so the
        // test leaves it a pause. If the release comes first on a slow Mac, the code starts on an
        // enrolled phone, where the same checks hold.
        try await Task.sleep(for: .milliseconds(300))
        await server.releaseAnswers(enroll)
        try await eventually("ready") { await new.probe.account.isReady }
        try await eventually("no code") { await new.probe.joinCode == .idle }
        #expect(try new.secrets.deviceKey()?.publicKey == enrolled, "a device key made over the enrolled one")
        #expect(await server.exact("POST /v1/account/joins") == 0)
    }

    /// The list from before and the yes to it are the server's word: the key it may hold stays on
    /// this phone, both copies.
    @Test func aReplayedListAndAYesNeverCostAKeyTheServerMayHold() async throws {
        let server = FakeServer()
        let (oldCloud, newCloud) = (InMemorySecretStore(), InMemorySecretStore())
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: oldCloud, newCloud: newCloud)
        let account = try #require(ID16(uuidString: await new.accountID))
        await server.rememberList(of: "ana")
        await server.loseAnswer("/v1/account/identity/replace", times: 1)
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        let taken = try #require(try new.secrets.pendingAccountKey(account)).key
        #expect(await server.headAccountKey(account) == taken.publicKey)

        await server.restoreList(of: "ana", shown: true)
        await server.takeRetiredLists()
        try newCloud.write(.accountKey(account), try #require(try oldCloud.read(.accountKey(account))))
        await new.engine.setActive(true)
        try await eventually("ready on the older list") { await new.probe.account.isReady }
        #expect(try new.secrets.keptAccountKey(account, signing: taken.publicKey) == taken, "the key went on the server's word")
        #expect(try new.secrets.pendingAccountKey(account) == nil, "the key stayed where it could pass for the account's")
    }

    /// The app's folder is new, and nothing in it decides: the Keychain keeps the Start Fresh key
    /// whose answer was lost.
    @Test func aReinstallNeverCostsAKeyTheServerMayHold() async throws {
        let first = FileManager.default.temporaryDirectory.appending(path: "join-reinstall-\(UUID().uuidString)")
        let second = FileManager.default.temporaryDirectory.appending(path: "join-reinstall-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let server = FakeServer()
        let (oldCloud, newCloud) = (InMemorySecretStore(), InMemorySecretStore())
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: oldCloud, newCloud: newCloud, directory: first)
        let account = try #require(ID16(uuidString: await new.accountID))
        await server.rememberList(of: "ana")
        await server.loseAnswer("/v1/account/identity/replace", times: 1)
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        let taken = try #require(try new.secrets.pendingAccountKey(account)).key
        #expect(await server.headAccountKey(account) == taken.publicKey)

        // A new folder and defaults, the same Keychain.
        await new.engine.setActive(false)
        await new.probe.stop()
        let suite = "NewDeviceJoinTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var config = MessagesEngineConfiguration(
            server: .dev, directory: second, clientHeader: "ios/1/1",
            secrets: FreshInstallSecrets(SyncedSecretStore(local: new.secrets, cloud: newCloud), defaults: defaults, directory: second),
            transport: server, devAuthSecret: "s"
        )
        config.accountKeyWait = 0.1
        config.accountKeyPoll = 0.05
        config.enrollRetryDelay = nil
        config.baseURL = Self.base
        let engine = MessagesEngine(config)
        let probe = Probe()
        await probe.attach(engine)

        await server.restoreList(of: "ana", shown: true)
        await server.takeRetiredLists()
        try newCloud.write(.accountKey(account), try #require(try oldCloud.read(.accountKey(account))))
        try await engine.signInForDevelopment(name: "ana")
        try await eventually("ready on the older list") { await probe.account.isReady }
        #expect(try new.secrets.keptAccountKey(account, signing: taken.publicKey) == taken, "the reinstall lost the key on the server's word")
        #expect(try new.secrets.pendingAccountKey(account) == nil, "the key stayed where it could pass for the account's")
        await engine.setActive(false)
        await probe.stop()
    }

    /// With history it has not sent up: its key is gone, the sealed records wait with the sign-out
    /// in `directory`. The network is back.
    private func joinedPhoneSignedOutOffline(_ server: FakeServer, directory: URL) async throws -> TestDevice {
        let (old, new) = try await twoPhones(server, directory: directory)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        _ = try await old.engine.allowJoin(try await old.engine.inspectJoin(text: text))
        try await eventually("ready") { await new.probe.account.isReady }
        let account = try #require(ID16(uuidString: await new.accountID))
        await old.engine.setActive(false)
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await ben.signUp(name: "ben", handle: "ben")
        await new.engine.setActive(true)
        try await eventually("the stream") { await new.probe.connection == .connected }
        await server.fail("/v1/history", times: 1000)
        let ana = try await ben.engine.lookUp(handle: "ana")
        let chat = try await ben.engine.openConversation(withAccount: ana.id)
        _ = await ben.send("hi", in: chat)
        try await eventually("waiting to go up") { await Self.unsent(new) > 0 }

        for path in ["/v1/account/settings", "/v1/devices", "/v1/auth"] { await server.fail(path, times: 1000) }
        try await new.engine.signOut()
        await new.engine.leavingTask?.value
        #expect(try new.secrets.read(.localAccountKey(account)) == nil)
        for path in ["/v1/history", "/v1/account/settings", "/v1/devices", "/v1/auth"] { await server.fail(path, times: 0) }
        return new
    }

    /// Its key goes at once; the sealed records wait with the sign-out.
    @Test func aJoinedPhonesOfflineSignOutKeepsItsHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-left-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let new = try await joinedPhoneSignedOutOffline(server, directory: directory)
        await new.engine.retryPendingSignOut()
        #expect(await server.history["ana"]?.isEmpty == false, "the history went with the key")
        let pendingJoined = try await new.engine.readPendingSignOutIDs()
        #expect(pendingJoined.isEmpty)
    }

    /// A 200 whose body is not JSON is no verdict: the records go again at the next try.
    @Test func anUnreadableAnswerNeverDropsAJoinedPhonesHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-left-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let new = try await joinedPhoneSignedOutOffline(server, directory: directory)
        await server.garble("POST /v1/history/records", times: 1)
        await new.engine.retryPendingSignOut()
        let pendingAfterGarble = try await new.engine.readPendingSignOutIDs()
        #expect(pendingAfterGarble.isEmpty == false, "the sign-out ended on an unreadable answer, its records dropped")
        await new.engine.retryPendingSignOut()
        #expect(await server.history["ana"]?.isEmpty == false, "the history went with the key")
        let pendingAfterRecovery = try await new.engine.readPendingSignOutIDs()
        #expect(pendingAfterRecovery.isEmpty)
    }

    /// A 426 is no verdict on the records.
    @Test func anUpdateRequiredNeverDropsAJoinedPhonesHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-left-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let new = try await joinedPhoneSignedOutOffline(server, directory: directory)
        await server.refuse("POST /v1/history/records", times: 1, status: 426, code: "upgrade_required")
        await new.engine.retryPendingSignOut()
        #expect(await server.history["ana"]?.isEmpty ?? true)
        let pendingAfter426 = try await new.engine.readPendingSignOutIDs()
        #expect(pendingAfter426.isEmpty == false, "a 426 ended the sign-out, its records dropped")
        // A new process on the same folder and Keychain.
        await new.engine.setActive(false)
        await new.probe.stop()
        let updated = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "s", secrets: new.secrets, directory: directory, cloud: InMemorySecretStore()
        )
        await updated.engine.retryPendingSignOut()
        #expect(await server.history["ana"]?.isEmpty == false, "the history went with the key")
        let pendingUpdated = try await updated.engine.readPendingSignOutIDs()
        #expect(pendingUpdated.isEmpty)
        await updated.probe.stop()
    }

    /// The server shows a newer list signed by a key it made up. The records go all the same: a
    /// device under another key would skip them.
    @Test func noListTheServerShowsDropsAJoinedPhonesHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-left-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let (first, starter) = try await phoneWithoutTheKey(server, oldCloud: InMemorySecretStore(), newCloud: InMemorySecretStore())
        try await starter.engine.replaceAccountKey()
        try await eventually("the second key") { await starter.probe.account.isReady }
        await first.engine.setActive(false)
        await starter.engine.reportJoinCapable()
        let new = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "s", directory: directory, cloud: InMemorySecretStore(), keyWait: 0.1
        )
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        _ = try await starter.engine.allowJoin(try await starter.engine.inspectJoin(text: text))
        try await eventually("ready") { await new.probe.account.isReady }
        let account = try #require(ID16(uuidString: await new.accountID))
        await starter.engine.setActive(false)
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await ben.signUp(name: "ben", handle: "ben")
        await new.engine.setActive(true)
        try await eventually("the stream") { await new.probe.connection == .connected }
        await server.fail("/v1/history", times: 1000)
        let ana = try await ben.engine.lookUp(handle: "ana")
        let chat = try await ben.engine.openConversation(withAccount: ana.id)
        _ = await ben.send("hi", in: chat)
        try await eventually("waiting to go up") { await Self.unsent(new) > 0 }

        for path in ["/v1/account/settings", "/v1/devices", "/v1/auth"] { await server.fail(path, times: 1000) }
        try await new.engine.signOut()
        await new.engine.leavingTask?.value
        #expect(try new.secrets.read(.localAccountKey(account)) == nil)
        for path in ["/v1/history", "/v1/account/settings", "/v1/devices", "/v1/auth"] { await server.fail(path, times: 0) }
        let trustHead = await starter.engine.trust[account]?.head
        let head = try #require(trustHead)
        let madeUp = AccountKey()
        let forged = try SignedDeviceList(
            signing: try DeviceListBuilder.replacement(
                after: head, newAccountKey: madeUp.publicKey, newDevice: (ID16.random(), DeviceKey().publicKey), nowMs: head.list.issuedAt + 1
            ),
            with: madeUp
        )
        let shown = try #require(try JSONSerialization.jsonObject(with: try Wire.encode(Wire.SignedList(forged))) as? [String: Any])
        await server.showList(of: "ana", shown)
        await new.engine.retryPendingSignOut()
        #expect(await server.history["ana"]?.isEmpty == false, "a made-up list dropped the history")
        let pendingMadeUp = try await new.engine.readPendingSignOutIDs()
        #expect(pendingMadeUp.isEmpty)
    }

    /// The older list is signed by the first key: a replay proves nothing, so the setting waits for
    /// the real list.
    @Test func anOlderListKeepsASignedOutPhonesSettingsWaiting() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-left-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let (first, starter) = try await phoneWithoutTheKey(
            server, oldCloud: InMemorySecretStore(), newCloud: InMemorySecretStore(), directory: directory
        )
        await server.rememberList(of: "ana")
        try await starter.engine.replaceAccountKey()
        try await eventually("the second key") { await starter.probe.account.isReady }
        await first.engine.setActive(false)
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await ben.signUp(name: "ben", handle: "ben")
        let benAccount = try await starter.engine.lookUp(handle: "ben")
        let chat = try await starter.engine.openConversation(withAccount: benAccount.id)
        for path in ["/v1/account/settings", "/v1/devices", "/v1/auth"] { await server.fail(path, times: 1000) }
        await starter.engine.setPinned(true, conversationID: chat)
        try await starter.engine.signOut()
        await starter.engine.leavingTask?.value
        for path in ["/v1/account/settings", "/v1/devices", "/v1/auth"] { await server.fail(path, times: 0) }
        await server.restoreList(of: "ana", shown: true)
        await starter.engine.retryPendingSignOut()
        let pendingReplayed = try await starter.engine.readPendingSignOutIDs()
        #expect(pendingReplayed.isEmpty == false, "a replayed list ended the sign-out, its setting dropped")
        await server.showRealList(of: "ana")
        await starter.engine.retryPendingSignOut()
        let pendingReal = try await starter.engine.readPendingSignOutIDs()
        #expect(pendingReal.isEmpty)
    }

    static func unsent(_ d: TestDevice) async -> Int {
        let store = await d.engine.store
        return Int((try? await store?.read { db in try db.int("SELECT count(*) FROM history_out") ?? 0 }) ?? 0)
    }

    /// iCloud Keychain lost it (its write failed), so it is the account's only copy.
    @Test func aReplacedSessionKeepsAnUnsettledKey() async throws {
        let server = FakeServer()
        let newCloud = InMemorySecretStore()
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: InMemorySecretStore(), newCloud: newCloud)
        let account = try #require(ID16(uuidString: await new.accountID))
        try await new.engine.replaceAccountKey()
        try await eventually("ready") { await new.probe.account.isReady }
        let made = try #require(try new.secrets.localAccountKey(account)).key
        try newCloud.forgetRetiredAccountKey(made.publicKey, account: account)
        try newCloud.delete(.accountKey(account))
        let body = Data(#"{"error":"session_invalid","message":"","reason":"device_replaced"}"#.utf8)
        await new.engine.handleSessionError(APIError.http(status: 401, code: "session_invalid", body: body, retryAfter: nil))
        #expect(try new.secrets.localAccountKey(account)?.key == made, "the server's word cost the account its only key")
    }

    /// An app stopped in between never keeps the key with nothing left to finish the erase.
    @Test func aJoinedKeyGoesBeforeTheSessionToken() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        _ = try await old.engine.allowJoin(try await old.engine.inspectJoin(text: text))
        try await eventually("ready") { await new.probe.account.isReady }
        let account = try #require(ID16(uuidString: await new.accountID))
        let secrets = new.secrets
        let called = Flag(), keyStayed = Flag()
        secrets.beforeDeviceItemsDeleted = {
            if !called.isSet, (try? secrets.read(.localAccountKey(account))) != nil { keyStayed.set() }
            called.set()
        }
        try await new.engine.signOut()
        #expect(called.isSet)
        #expect(!keyStayed.isSet, "the joined key outlived the session's token")
    }

    /// No return to Plain is needed.
    @Test func aJoinedPhoneStartsMessagesAtOnce() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await new.engine.setActive(true)
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        _ = try await old.engine.allowJoin(try await old.engine.inspectJoin(text: text))
        try await eventually("ready") { await new.probe.account.isReady }
        try await eventually("the stream") { await new.probe.connection == .connected }
    }

    /// For longer than the join's own tries: setup's retry takes over.
    @Test func anOutageAfterTheKeyCameFinishesByItself() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server, fast: true, enrollRetry: 0.05)
        await new.engine.setActive(true)
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        await server.fail("/v1/devices", times: 30)
        let request = try await old.engine.inspectJoin(text: text)
        let allowing = Task { try? await old.engine.allowJoin(request) }
        defer { allowing.cancel() }
        try await eventually("ready after the outage") { await new.probe.account.isReady }
        try await eventually("the stream") { await new.probe.connection == .connected }
    }

    @Test func anEndedSignInClosesTheCode() async throws {
        let server = FakeServer()
        let (_, new) = try await twoPhones(server)
        await new.engine.startJoinCode(isPad: false)
        _ = try await shownCode(new)
        await server.expireSessions(of: "ana")
        try await eventually("sign in again") { await new.probe.account == .signInAgain }
        try await eventually("the code goes") { await new.probe.joinCode == .idle }
    }

    /// A phone holds only the key a scan brought, not enrolled. A Start Fresh the server never
    /// takes leaves it; one it takes names it as the key it replaced. After a refused one, the
    /// scanned key may still come through iCloud Keychain and set the phone up: the refused key is
    /// kept apart, never dropped, as a refusal is the server's word.
    @Test func aRefusedStartFreshKeyIsKeptApart() async throws {
        let server = FakeServer()
        let (oldCloud, newCloud) = (InMemorySecretStore(), InMemorySecretStore())
        let (_, new) = try await phoneWithoutTheKey(server, oldCloud: oldCloud, newCloud: newCloud)
        let account = try #require(ID16(uuidString: await new.accountID))
        await server.refuse("/v1/account/identity/replace", times: 1, status: 400, code: "malformed")
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        let refused = try #require(try new.secrets.pendingAccountKey(account)).key

        try newCloud.write(.accountKey(account), try #require(try oldCloud.read(.accountKey(account))))
        try await eventually("ready with the account's key") { await new.probe.account.isReady }
        #expect(try new.secrets.read(.pendingAccountKey(account)) == nil)
        #expect(try new.secrets.localAccountKey(account) == nil)
        #expect(try new.secrets.read(.replacedAccountKey(account)) == nil)
        #expect(try new.secrets.keptAccountKey(account, signing: refused.publicKey) == refused, "the refused key went on the server's word")
    }

    @Test func aRefusedStartFreshKeepsTheJoinedKey() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server, fast: true)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        await server.fail("/v1/devices", times: 1000)
        let request = try await old.engine.inspectJoin(text: text)
        let allowing = Task { try? await old.engine.allowJoin(request) }
        defer { allowing.cancel() }
        let account = try #require(ID16(uuidString: await new.accountID))
        try await eventually("the joined key kept, the code closed") {
            let closed = await new.probe.joinCode == .idle
            return closed && (try? new.secrets.localAccountKey(account))?.provenance == .joined
        }
        let joined = try #require(try new.secrets.localAccountKey(account)).key
        #expect(await !new.probe.account.isReady)

        await server.fail("/v1/account/identity/replace", times: 1000)
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        let after = try #require(try new.secrets.localAccountKey(account))
        #expect(after.provenance == .joined)
        #expect(after.key.signing.seed == joined.signing.seed)

        await server.fail("/v1/account/identity/replace", times: 0)
        await server.fail("/v1/devices", times: 0)
        try await new.engine.replaceAccountKey()
        try await eventually("ready") { await new.probe.account.isReady }
        let made = try #require(try new.secrets.localAccountKey(account))
        #expect(made.provenance == .made(replaced: joined.publicKey))
        #expect(made.key.publicKey != joined.publicKey)
    }

    /// After the sign-out's first try, not when the network comes back.
    @Test func signOutForgetsTheJoinedKeyAtOnce() async throws {
        for offline in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appending(path: "join-signout-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let server = FakeServer()
            let (old, new) = try await twoPhones(server, directory: directory)
            await new.engine.startJoinCode(isPad: false)
            let text = try await shownCode(new)
            _ = try await old.engine.allowJoin(try await old.engine.inspectJoin(text: text))
            try await eventually("ready") { await new.probe.account.isReady }
            let account = try #require(ID16(uuidString: await new.accountID))
            let device = try #require(await new.engine.own?.device)
            if offline { await server.fail("/v1/", times: 1000) }
            try await new.engine.signOut()
            // Sent or not: the phone may be borrowed.
            #expect(try new.secrets.read(.localAccountKey(account)) == nil, "offline: \(offline)")
            if offline {
                // The entry stays until the account's next enrollment.
                #expect(await server.devicesOf("ana").contains(device))
            } else {
                // Signed with the copy Sign Out held.
                try await eventually("off the list") { await !server.devicesOf("ana").contains(device) }
            }
            await new.engine.leavingTask?.value
        }
    }

    /// The key's item cannot be read or deleted while locked, and the session's token goes all the
    /// same. The key is noted to go, as no token is left to recognize the sign-out by.
    @Test func aLockedSignOutForgetsTheJoinedKeyAtTheNextStart() async throws {
        try await lockedSignOut(noteStuck: false)
    }

    /// The key is gone but its folder cannot be written, so the account stays held: no later key of
    /// it is taken for the one noted.
    @Test func aNoteThatCannotBeClearedStillHoldsTheAccount() async throws {
        try await lockedSignOut(noteStuck: true)
    }

    private func lockedSignOut(noteStuck: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-locked-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let (old, new) = try await twoPhones(server, directory: directory)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        _ = try await old.engine.allowJoin(try await old.engine.inspectJoin(text: text))
        try await eventually("ready") { await new.probe.account.isReady }
        let account = try #require(ID16(uuidString: await new.accountID))
        let item = SecretItem.localAccountKey(account)
        new.secrets.refusesRead = { $0 == item }
        new.secrets.refusesDelete = { $0 == item }
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await new.engine.signOut()
        }
        #expect(try new.secrets.read(.session) != nil, "unreadable local key must not commit sign-out")
        // Once readable, a refused delete still writes `forget-joined-key`.
        new.secrets.refusesRead = nil
        try await new.engine.signOut()
        // Each wait that cannot be cancelled is named and bounded, so a step that never ends fails
        // the test with its name.
        try await within("the sign-out leaves", seconds: 30) { await new.engine.leavingTask?.value }
        new.secrets.refusesDelete = nil
        #expect(try new.secrets.read(.session) == nil, "the token stayed")
        #expect(try new.secrets.read(item) != nil, "a locked phone deleted the key")
        await new.engine.setActive(false)
        try await within("the signed-out phone's probe stops", seconds: 30) { await new.probe.stop() }

        // The note cannot be cleared. Set before the app starts, whose first event already boots
        // it.
        if noteStuck { try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path) }
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
        let again = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "s", secrets: new.secrets, directory: directory, cloud: InMemorySecretStore()
        )
        try await within("the app boots again", seconds: 30) { await again.engine.boot() }
        #expect(try new.secrets.read(item) == nil, "the joined key outlived its sign-out")
        if noteStuck {
            let forgotten = try await within("the noted keys are forgotten", seconds: 30) { await again.engine.forgetNotedJoinedKeys() }
            #expect(forgotten == [account], "a note that stayed on disk let its account go")
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            let remainingNoted = try await within("the note goes once it can", seconds: 30) { await again.engine.forgetNotedJoinedKeys() }
            #expect(remainingNoted?.isEmpty == true, "the note stayed once it could go")
        }
        try await within("the app's probe stops", seconds: 30) { await again.probe.stop() }
    }

    /// Its key's item cannot be read or deleted then, so it is noted to go.
    @Test func aRemovalWhileLockedForgetsTheJoinedKeyAtTheNextStart() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-removed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let (old, new) = try await twoPhones(server, directory: directory)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        _ = try await old.engine.allowJoin(try await old.engine.inspectJoin(text: text))
        try await eventually("ready") { await new.probe.account.isReady }
        let account = try #require(ID16(uuidString: await new.accountID))
        let item = SecretItem.localAccountKey(account)
        new.secrets.refusesRead = { $0 == item }
        new.secrets.refusesDelete = { $0 == item }
        let removed = Data(#"{"error":"session_invalid","message":"","reason":"device_removed"}"#.utf8)
        await new.engine.handleSessionError(APIError.http(status: 401, code: "session_invalid", body: removed, retryAfter: nil))
        new.secrets.refusesRead = nil
        new.secrets.refusesDelete = nil
        #expect(try new.secrets.read(item) != nil, "a locked phone deleted the key")
        await new.engine.setActive(false)
        await new.probe.stop()

        let again = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "s", secrets: new.secrets, directory: directory, cloud: InMemorySecretStore()
        )
        await again.engine.boot()
        #expect(try new.secrets.read(item) == nil, "the removed phone kept the joined key")
        await again.probe.stop()
    }

    /// No session starts that could use the key again.
    @Test func aSignInWaitsUntilANotedJoinedKeyIsGone() async throws {
        try await signInWaits(unreadable: nil)
    }

    /// Unreadable notes are never taken as clear.
    @Test func aSignInWaitsWhileTheNotesCannotBeRead() async throws {
        try await signInWaits(unreadable: .file)
    }

    /// Asking whether the file exists would say no here, so the notes are read, and only a file
    /// that surely is not there means none.
    @Test func aSignInWaitsWhileTheNotesFolderCannotBeSearched() async throws {
        try await signInWaits(unreadable: .folder)
    }

    private enum Unreadable { case file, folder }

    private func signInWaits(unreadable: Unreadable?) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-removed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let (old, new) = try await twoPhones(server, directory: directory)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        _ = try await old.engine.allowJoin(try await old.engine.inspectJoin(text: text))
        try await eventually("ready") { await new.probe.account.isReady }
        let account = try #require(ID16(uuidString: await new.accountID))
        let item = SecretItem.localAccountKey(account)
        new.secrets.refusesRead = { $0 == item }
        new.secrets.refusesDelete = { $0 == item }
        let removed = Data(#"{"error":"session_invalid","message":"","reason":"device_removed"}"#.utf8)
        await new.engine.handleSessionError(APIError.http(status: 401, code: "session_invalid", body: removed, retryAfter: nil))
        let notes = directory.appending(path: "forget-joined-key")
        #expect(FileManager.default.fileExists(atPath: notes.path), "no note was written")
        let locked: (path: String, mode: Int)? = switch unreadable {
        case .file?: (notes.path, 0o644)
        case .folder?: (directory.path, 0o755)
        case nil: nil
        }
        if let locked {
            new.secrets.refusesRead = nil
            new.secrets.refusesDelete = nil
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        }
        defer { if let locked { try? FileManager.default.setAttributes([.posixPermissions: locked.mode], ofItemAtPath: locked.path) } }
        await #expect(throws: (any Error).self) { try await new.engine.signInForDevelopment(name: "ana") }
        if let locked { try FileManager.default.setAttributes([.posixPermissions: locked.mode], ofItemAtPath: locked.path) }
        new.secrets.refusesRead = nil
        new.secrets.refusesDelete = nil
        #expect(try new.secrets.read(item) != nil)
        try await new.engine.signInForDevelopment(name: "ana")
        #expect(try new.secrets.read(item) == nil, "a session started beside the removed phone's key")
    }

    /// The phone is locked and its disk full: neither the key, the note that deletes it nor the
    /// session's end can be written. The scan's checkpoint goes with the session's end, so the next
    /// sign-in never takes the key up again.
    @Test func aRemovalThatCannotBeNotedNeverServesTheKeyToTheNextSignIn() async throws {
        try await removalThatCannotBeNoted(restartFirst: false)
    }

    /// The token stayed beside the session, so the start hears the removal again and finishes it.
    @Test func aRemovalThatCannotBeNotedIsFinishedAtTheNextStart() async throws {
        try await removalThatCannotBeNoted(restartFirst: true)
    }

    private func removalThatCannotBeNoted(restartFirst: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-full-\(UUID().uuidString)")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let server = FakeServer()
        let (old, new) = try await twoPhones(server, directory: directory)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        _ = try await old.engine.allowJoin(try await old.engine.inspectJoin(text: text))
        try await eventually("ready") { await new.probe.account.isReady }
        let account = try #require(ID16(uuidString: await new.accountID))
        let device = try #require(await new.engine.session?.deviceID.flatMap(ID16.init(uuidString:)))
        let item = SecretItem.localAccountKey(account)
        await server.endSessions(of: [device], except: nil, reason: "device_removed")
        new.secrets.refusesRead = { $0 == item }
        new.secrets.refusesDelete = { $0 == item }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        let removed = Data(#"{"error":"session_invalid","message":"","reason":"device_removed"}"#.utf8)
        await new.engine.handleSessionError(APIError.http(status: 401, code: "session_invalid", body: removed, retryAfter: nil))
        try await eventually("sign in again") { await new.probe.account == .signInAgain }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        new.secrets.refusesRead = nil
        new.secrets.refusesDelete = nil
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "forget-joined-key").path), "a note was written")
        #expect(try new.secrets.read(.session) != nil, "the token went before the session's end was on disk")
        #expect(try new.secrets.read(item) != nil)

        if restartFirst {
            await new.engine.setActive(false)
            await new.probe.stop()
            let again = await TestDevice.make(
                transport: server, baseURL: Self.base, secret: "s", secrets: new.secrets, directory: directory,
                cloud: InMemorySecretStore(), keyWait: 0.1
            )
            await again.engine.boot()
            await again.engine.setActive(true)
            try await eventually("the removal heard again") { await again.probe.account == .signInAgain }
            #expect(try new.secrets.read(item) == nil, "the removed phone kept the joined key")
            await again.probe.stop()
        } else {
            try await new.engine.signInForDevelopment(name: "ana")
            try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
            #expect(await !new.probe.account.isReady, "a session set up on the removed phone's key")
            #expect(try new.secrets.read(item) == nil, "the removed phone kept the joined key")
        }
    }

    /// The disk is full, so the checkpoint cannot be written: the key is not kept, nothing enrolls,
    /// and the answer stays for the next look.
    @Test func aJoinWhoseCheckpointCannotBeSavedWaitsForRoom() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-nospace-\(UUID().uuidString)")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let server = FakeServer()
        let (old, new) = try await twoPhones(server, directory: directory)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        let account = try #require(ID16(uuidString: await new.accountID))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        let blob = "GET /v1/account/joins/mine/blob"
        let allowing = Task { try? await old.engine.allowJoin(try await old.engine.inspectJoin(text: text)) }
        defer { allowing.cancel() }
        try await eventually("the answer sent") { await server.count("PUT /v1/account/joins/") > 0 }
        let looked = await server.count(blob)
        try await eventually("looked again") { await server.count(blob) >= looked + 2 }
        #expect(try new.secrets.localAccountKey(account) == nil, "a key kept without its checkpoint on disk")
        #expect(await !new.probe.account.isReady, "set up without the checkpoint on disk")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        try await eventually("ready with the key the scan brought") { await new.probe.account.isReady }
        #expect(try new.secrets.localAccountKey(account)?.provenance == .joined)
    }

    /// No token and no recorded end: an erase that could not delete the session's file. The scan's
    /// checkpoint goes with it.
    @Test func aSessionWithoutItsTokenNeverServesTheJoinedKey() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "join-tokenless-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let (old, new) = try await twoPhones(server, directory: directory)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        _ = try await old.engine.allowJoin(try await old.engine.inspectJoin(text: text))
        try await eventually("ready") { await new.probe.account.isReady }
        let account = try #require(ID16(uuidString: await new.accountID))
        let item = SecretItem.localAccountKey(account)
        await new.engine.setActive(false)
        await new.probe.stop()
        try new.secrets.delete(.session)
        let again = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "s", secrets: new.secrets, directory: directory,
            cloud: InMemorySecretStore(), keyWait: 0.1
        )
        await again.engine.boot()
        try await again.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await again.probe.setupStep == .keyMissing }
        #expect(await !again.probe.account.isReady, "a sign-in set up on the joined key of a session that was gone")
        #expect(try new.secrets.read(item) == nil, "the joined key stayed")
        await again.probe.stop()
    }

    /// A removed phone (lost, borrowed) keeps no key; a replacement elsewhere makes this device's
    /// own copy worthless.
    @Test func aRemovalOrAReplacementElsewhereForgetsTheJoinedKey() async throws {
        for reason in ["device_removed", "device_replaced"] {
            let server = FakeServer()
            let (old, new) = try await twoPhones(server)
            await new.engine.startJoinCode(isPad: false)
            let text = try await shownCode(new)
            _ = try await old.engine.allowJoin(try await old.engine.inspectJoin(text: text))
            try await eventually("ready") { await new.probe.account.isReady }
            let account = try #require(ID16(uuidString: await new.accountID))
            let body = Data(#"{"error":"session_invalid","message":"","reason":"\#(reason)"}"#.utf8)
            await new.engine.handleSessionError(APIError.http(status: 401, code: "session_invalid", body: body, retryAfter: nil))
            try await eventually("sign in again, \(reason)") { await new.probe.account == .signInAgain }
            #expect(try new.secrets.read(.localAccountKey(account)) == nil, "\(reason)")
        }
    }

    /// It stands beside the new key's own item, never over it. A new key whose item went missing is
    /// written back by the phone that made it.
    @Test func aLateOldKeyAfterStartFreshIsReplacedAgain() async throws {
        let server = FakeServer()
        let cloud = InMemorySecretStore()
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: cloud)
        try await old.signUp(name: "ana", handle: "ana")
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldKey = try #require(try cloud.accountKey(account))
        let fresh = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: cloud, keyWait: 0.1)
        try cloud.delete(.syncedAccountKey(account, oldKey.publicKey))
        try cloud.delete(.accountKey(account))
        try await fresh.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await fresh.probe.setupStep == .keyMissing }
        try await fresh.engine.replaceAccountKey()
        try await eventually("ready") { await fresh.probe.account.isReady }
        let made = try #require(try fresh.secrets.localAccountKey(account))
        if case .made = made.provenance {} else { Issue.record("the new key is not marked made") }
        try cloud.write(.accountKey(account), oldKey.signing.seed)
        try cloud.write(.syncedAccountKey(account, oldKey.publicKey), oldKey.signing.seed)
        #expect(try cloud.accountKey(account, signing: made.key.publicKey) == made.key)
        #expect(await fresh.engine.ownAccountKey(account) == made.key)
        try cloud.delete(.syncedAccountKey(account, made.key.publicKey))
        await fresh.engine.repairSyncedAccountKey()
        #expect(try cloud.accountKey(account, signing: made.key.publicKey) == made.key)
        // The older builds' item holds the replaced key again (a late write): it moves to the new
        // key, so an older build finds the key that serves.
        try cloud.write(.accountKey(account), oldKey.signing.seed)
        await fresh.engine.repairSyncedAccountKey()
        #expect(try cloud.read(.accountKey(account)) == made.key.signing.seed, "older builds left on the replaced key")
    }

    /// A server that lies yes to Start Fresh (review adv23; accepted in docs/decisions.md): the
    /// phone takes its new key B and retires A, which the account still has. When the server
    /// tells the truth again (A is current, this phone in no list), the phone is signed out with
    /// that reason; signed in again it asks for the key (Use Another Device or Start Fresh), and
    /// Start Fresh works, once. Never a loop, never a phone that looks set up and hears nothing.
    @Test func aStartFreshTheServerLiedAboutEndsInAWayBack() async throws {
        let server = FakeServer()
        let oldCloud = InMemorySecretStore()
        let newCloud = InMemorySecretStore()
        let (old, new) = try await phoneWithoutTheKey(server, oldCloud: oldCloud, newCloud: newCloud)
        let account = try #require(ID16(uuidString: await new.accountID))
        let a = try #require(try oldCloud.accountKey(account))
        // A reaches this phone's iCloud Keychain while Start Fresh is on its way; the server lies.
        await server.lieOnReplace(of: "ana") {
            try? newCloud.write(.accountKey(account), a.signing.seed)
            try? newCloud.write(.syncedAccountKey(account, a.publicKey), a.signing.seed)
        }
        try await new.engine.replaceAccountKey()
        try await eventually("set up on the lie") { await new.probe.account.isReady }
        let b = try #require(try new.secrets.localAccountKey(account)).key
        #expect(b != a)
        #expect(await server.headAccountKey(account) == a.publicKey, "the lie changed the account")
        // The accepted cost: A left this phone's iCloud Keychain. The other phone is untouched.
        #expect(try newCloud.accountKey(account, signing: a.publicKey) == nil)
        #expect(await old.probe.account.isReady)

        // The truth: A is the account's key, and this phone is in no list.
        await server.tellTheTruth(of: "ana")
        let removed = Data(#"{"error":"session_invalid","message":"","reason":"device_removed"}"#.utf8)
        await new.engine.handleSessionError(APIError.http(status: 401, code: "session_invalid", body: removed, retryAfter: nil))
        try await eventually("sign in again") { await new.probe.account == .signInAgain }

        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask again") { await new.probe.setupStep == .keyMissing }
        let replace = "POST /v1/account/identity/replace"
        let sent = await server.exact(replace)
        try await new.engine.replaceAccountKey()
        try await eventually("set up by Start Fresh") { await new.probe.account.isReady }
        #expect(await server.exact(replace) == sent + 1, "Start Fresh was sent more than once")
        let c = try #require(await server.headAccountKey(account))
        #expect(c != a.publicKey && c != b.publicKey)
        #expect(try new.secrets.localAccountKey(account)?.key.publicKey == c)
    }
}
