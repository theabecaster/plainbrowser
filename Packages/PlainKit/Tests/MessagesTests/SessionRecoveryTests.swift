import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Storage S11.7: a damaged `session.json` or remembered Sign Out ends after three launches, in the
/// same person's sign-in or in an empty phone.
@Suite(.serialized) struct SessionRecoveryTests {
    typealias R = SessionRecovery
    typealias Old = StoreRecoveryTests

    // MARK: The decision

    @Test func onlySureEvidenceDecides() {
        for leaving in R.Answer.allCases {
            for tokenReadable in [false, true] {
                for store in R.StoreOwner.allCases {
                    let e = R.Evidence(leaving: leaving, tokenReadable: tokenReadable, store: store)
                    let known = tokenReadable && leaving != .unknown && store != .unknown
                    let expected: R.Step = !known ? .wait : leaving == .no && store == .thisDevice ? .rebuild : .erase
                    #expect(R.step(e) == expected, "\(e)")
                }
            }
        }
        #expect(R.signOutStep(.unreadable) == .wait)
        #expect(R.signOutStep(.absent) == .drop)
        #expect(R.signOutStep(.owned(.init(accountID: "a", tokenID: "b"))) == .finish)
    }

    @Test func whatIsDamaged() {
        let id = ID16.random().uuidString
        for text in ["", "{", "[]", "{}", "null", "{\"accountID\":7}", "{\"accountID\":\"x\"}", "\u{0}\u{0}\u{0}"] {
            #expect(R.isDamagedSession(Data(text.utf8)), "\(text)")
            #expect(R.isDamagedSignOut(Data(text.utf8)), "\(text)")
        }
        #expect(!R.isDamagedSession(Data("{\"accountID\":\"\(id)\",\"method\":{\"new\":1}}".utf8)), "a newer build's")
        #expect(R.isDamagedSignOut(Data("{\"accountID\":\"\(id)\"}".utf8)))
        #expect(!R.isDamagedSignOut(Data("{\"accountID\":\"\(id)\",\"tokenID\":\"\(ID16.random().hex)\"}".utf8)))
        #expect(!R.isDamagedSignOut(Data([1])), "an old build's, read elsewhere")
    }

    // MARK: session.json

    private static let damaged = Data("{\"accountID\":\"".utf8)
    private static let session = "session.json"

    private static func damage(_ old: Old.Closed) throws { try damaged.write(to: old.phone.url(session)) }

    /// Launches that change nothing: the file stays as it is, and so do the store and the keys.
    private static func launches(_ count: Int, of old: Old.Closed, as bytes: Data = damaged) async throws {
        let token = try old.phone.secrets.read(.session)
        for launch in 0..<count {
            let boot = await old.phone.launch()
            await boot.engine.setActive(true)
            #expect(await boot.engine.sessionFileUnreadable, "launch \(launch)")
            try await Old.quit(boot)
            #expect(try Data(contentsOf: old.phone.url(session)) == bytes)
            #expect(old.phone.has("messages.sqlite") && !old.phone.has("pending-folder-erase"))
            #expect(Set(try old.phone.secrets.prekeyIDs()) == old.prekeys)
            #expect(try old.phone.secrets.read(.session) == token)
        }
    }

    /// The history stays, the person signs in again, and what was not sent goes once.
    @Test(.timeLimit(.minutes(3))) func theSamePersonSignsInAgain() async throws {
        let old = try await Old.chatted()
        defer { old.phone.remove() }
        let offline = await old.phone.launch()
        await old.phone.server.refuse("POST /v1/bundles", times: 50, status: 503, code: "unavailable")
        await offline.engine.boot()
        _ = await offline.send("not sent yet", in: old.chat)
        try await Old.quit(offline)
        let token = try #require(try old.phone.secrets.read(.session))
        try Self.damage(old)
        try await Self.launches(FixedChoices.damagedLedgerRecoveryAttempts - 1, of: old)

        let ana = await old.phone.launch()
        await ana.engine.boot()
        try await eventually("sign in again") { if case .signInAgain = await ana.probe.account { true } else { false } }
        #expect(await ana.texts(in: old.chat).starts(with: ["from ana", "from ben"]))
        #expect(try old.phone.secrets.read(.session) == nil)
        #expect(try ResetProofVault(old.phone.secrets).entries().values.allSatisfy { $0.account == ResetProofVault.unknownAccount })
        #expect(try ResetProofVault(old.phone.secrets).holds(token))
        #expect(!old.phone.has(MessagesEngine.ledgerDamageCountFileName))

        await old.phone.server.refuse("POST /v1/bundles", times: 0, status: 503, code: "unavailable")
        try await ana.engine.signInForDevelopment(name: "ana")
        try await Old.ready(ana)
        #expect(await ana.texts(in: old.chat).starts(with: ["from ana", "from ben"]))
        try await eventually("it goes") { await old.ben.texts(in: old.chat).contains("not sent yet") }
        #expect(await old.ben.texts(in: old.chat).count(where: { $0 == "not sent yet" }) == 1)
        let now = try #require(await Old.device(ana))
        #expect(await old.phone.server.devicesOf("ana") == [now])
        try await Old.quit(ana)
        try await Old.quit(old.ben)
    }

    @Test(.timeLimit(.minutes(3))) func anotherPersonSeesNothingOfIt() async throws {
        let old = try await Old.chatted()
        defer { old.phone.remove() }
        try Self.damage(old)
        try await Self.launches(FixedChoices.damagedLedgerRecoveryAttempts - 1, of: old)
        let phone = await old.phone.launch()
        await phone.engine.boot()
        await #expect(throws: MessagesError.differentAccount) { try await phone.engine.signInForDevelopment(name: "eve") }
        try await phone.engine.confirmAccountSwitch()
        try await eventually("eve's handle") { if case .needsHandle = await phone.probe.account { true } else { false } }
        try await phone.engine.setHandle("eve")
        try await Old.ready(phone)
        #expect(await phone.texts(in: old.chat).isEmpty)
        #expect(await phone.probe.conversations.isEmpty)
        try await Old.quit(phone)
        try await Old.quit(old.ben)
    }

    enum Nobody: CaseIterable { case noKey, otherKey, noStore, damagedStore, otherSelf, signOutRemembered, signOutDamaged, tokenLeaving }

    /// Nothing says surely whose the files are, or their person had asked for them to go.
    @Test(.timeLimit(.minutes(3)), arguments: Nobody.allCases)
    func whatIsNobodysGoes(why: Nobody) async throws {
        let old = try await Old.chatted()
        defer { old.phone.remove() }
        let token = try #require(try old.phone.secrets.read(.session))
        let id = try #require(PendingSignOuts.id(of: token))
        let joined = ID16.random()
        try old.phone.secrets.storeJoined(AccountKey(), account: joined)
        try Self.damage(old)
        try await Self.launches(FixedChoices.damagedLedgerRecoveryAttempts - 1, of: old)
        switch why {
        case .noKey: try old.phone.secrets.delete(.deviceKey)
        case .otherKey: try old.phone.secrets.store(DeviceKey())
        case .noStore: try FileManager.default.removeItem(at: old.phone.store)
        case .damagedStore: try Old.damage(old.phone.store, .noise)
        case .otherSelf:
            try await Old.raw(old.phone.store) { db in try db.execute(sql: "UPDATE account SET self_contact_id = 99999") }
        case .signOutRemembered:
            try JSONEncoder().encode(MessagesEngine.PendingSignOutIntent(accountID: ID16.random().uuidString, tokenID: id.hex))
                .write(to: old.phone.url("pending-signout-intent"))
        case .signOutDamaged: try Data("{".utf8).write(to: old.phone.url("pending-signout-intent"))
        case .tokenLeaving: try old.phone.secrets.write(.signOutToken(id), token)
        }

        let phone = await old.phone.launch()
        await phone.engine.setActive(true)
        await phone.engine.checkEndedAccount()
        #expect(await phone.engine.session == nil)
        #expect(await !phone.engine.sessionFileUnreadable)
        for name in [Self.session, "messages.sqlite", "Attachments", "pending-folder-erase"] { #expect(!old.phone.has(name), "\(name)") }
        #expect(try old.phone.secrets.localAccountKey(joined) == nil, "a key a scan brought goes")
        // A damaged Sign Out was counted once itself; the next launch takes that back.
        if why != .signOutDamaged { #expect(!old.phone.has(MessagesEngine.ledgerDamageCountFileName)) }
        try await phone.engine.signInForDevelopment(name: "ana")
        try await Old.ready(phone)
        try await Old.quit(phone)
        try await Old.quit(old.ben)
    }

    enum Unsure: CaseIterable { case deviceKey, token, store, resetMarker, eraseMarker, signOutFile, pendingSignOuts, sessionFile }

    /// While anything cannot be read, nothing changes, however many launches pass.
    @Test(.timeLimit(.minutes(3)), arguments: Unsure.allCases)
    func whatCannotBeReadDecidesNothing(what: Unsure) async throws {
        let old = try await Old.chatted()
        defer { old.phone.remove() }
        try Self.damage(old)
        try await Self.launches(FixedChoices.damagedLedgerRecoveryAttempts - 1, of: old)
        let secrets = old.phone.secrets
        let files: [URL] = switch what {
        case .resetMarker: [old.phone.url("store-reset")]
        case .eraseMarker: [old.phone.url("pending-folder-erase")]
        case .signOutFile: [old.phone.url("pending-signout-intent")]
        case .pendingSignOuts: [old.phone.url("signouts.json")]
        case .sessionFile: [old.phone.url(Self.session)]
        default: []
        }
        switch what {
        case .deviceKey: secrets.refusesRead = { $0 == .deviceKey }
        case .token: secrets.refusesRead = { $0 == .session }
        case .store: try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: old.phone.store.path)
        default: for url in files { FileRead.FaultSeam.fail(url) }
        }
        for _ in 0..<3 {
            let boot = await old.phone.launch()
            await boot.engine.boot()
            #expect(await boot.engine.session == nil)
            try await Old.quit(boot)
        }
        secrets.refusesRead = nil
        for url in files { FileRead.FaultSeam.clear(url) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: old.phone.store.path)
        #expect(try Data(contentsOf: old.phone.url(Self.session)) == Self.damaged)
        #expect(Set(try secrets.prekeyIDs()) == old.prekeys)
        #expect(try secrets.read(.session) != nil)

        let ana = await old.phone.launch()
        await ana.engine.boot()
        try await eventually("sign in again") { if case .signInAgain = await ana.probe.account { true } else { false } }
        #expect(await ana.texts(in: old.chat).starts(with: ["from ana", "from ben"]))
        try await Old.quit(ana)
        try await Old.quit(old.ben)
    }

    @Test(.timeLimit(.minutes(2))) func aNewerBuildsFileIsLeftAlone() async throws {
        let old = try await Old.chatted()
        defer { old.phone.remove() }
        let account = try #require(await old.phone.server.accountID(of: "ana"))
        let newer = Data("{\"accountID\":\"\(account.uuidString)\",\"method\":{\"new\":1}}".utf8)
        try Self.damage(old)
        try await Self.launches(FixedChoices.damagedLedgerRecoveryAttempts - 1, of: old)
        try newer.write(to: old.phone.url(Self.session))
        try await Self.launches(1, of: old, as: newer)
        #expect(!old.phone.has(MessagesEngine.ledgerDamageCountFileName), "it ends the row")
        try await Self.launches(FixedChoices.damagedLedgerRecoveryAttempts + 1, of: old, as: newer)
        try await Old.quit(old.ben)
    }

    /// The erase and the new file, stopped in the middle, are done by the next launch.
    @Test(.timeLimit(.minutes(3)), arguments: [false, true])
    func aStopIsFinishedByTheNextLaunch(erase: Bool) async throws {
        let old = try await Old.chatted()
        defer { old.phone.remove() }
        try Self.damage(old)
        try await Self.launches(FixedChoices.damagedLedgerRecoveryAttempts - 1, of: old)
        if erase { try old.phone.secrets.delete(.deviceKey) }
        let third = await old.phone.launch {
            if erase { await $0.setSessionFileRemoveFails(true) } else { await $0.setSessionFileWriteFails(true) }
        }
        await third.engine.boot()
        #expect(await third.engine.session == nil)
        #expect(try Data(contentsOf: old.phone.url(Self.session)) == Self.damaged)
        try await Old.quit(third)

        let fourth = await old.phone.launch()
        await fourth.engine.setActive(true)
        if erase {
            await fourth.engine.checkEndedAccount()
            #expect(await fourth.engine.session == nil)
            #expect(!old.phone.has("messages.sqlite") && !old.phone.has(Self.session))
        } else {
            // The token went to the vault before the stop; the store still says whose it is.
            try await eventually("sign in again") { if case .signInAgain = await fourth.probe.account { true } else { false } }
        }
        try await Old.quit(fourth)
        try await Old.quit(old.ben)
    }

    // MARK: The remembered Sign Out

    @Test(.timeLimit(.minutes(3))) func aDamagedSignOutIsFinished() async throws {
        let old = try await Old.chatted()
        defer { old.phone.remove() }
        let url = old.phone.url("pending-signout-intent")
        try Data("{".utf8).write(to: url)
        for _ in 1..<FixedChoices.damagedLedgerRecoveryAttempts {
            let boot = await old.phone.launch()
            await boot.engine.setActive(true)
            #expect(await boot.engine.pendingSignOutIntentUnreadable)
            #expect(await boot.engine.session != nil)
            try await Old.quit(boot)
            #expect(try Data(contentsOf: url) == Data("{".utf8))
        }
        let last = await old.phone.launch()
        await last.engine.setActive(true)
        try await eventually("signed out") { await last.engine.session == nil }
        for name in ["pending-signout-intent", "messages.sqlite", Self.session, MessagesEngine.ledgerDamageCountFileName] {
            #expect(!old.phone.has(name), "\(name)")
        }
        try await Old.quit(last)
        try await Old.quit(old.ben)
    }

    @Test(.timeLimit(.minutes(3))) func aDamagedSignOutWithNobodyHereGoes() async throws {
        let phone = Old.Phone()
        defer { phone.remove() }
        try FileManager.default.createDirectory(at: phone.directory, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: phone.url("pending-signout-intent"))
        for launch in 1...FixedChoices.damagedLedgerRecoveryAttempts {
            let boot = await phone.launch()
            await boot.engine.boot()
            #expect(phone.has("pending-signout-intent") == (launch < FixedChoices.damagedLedgerRecoveryAttempts))
            try await Old.quit(boot)
        }
        let ana = await phone.launch()
        try await ana.signUp(name: "ana", handle: "ana")
        try await Old.quit(ana)
    }

    /// The new file cannot be written: nobody is signed out on a guess, and the next launch does it.
    @Test(.timeLimit(.minutes(3))) func anUnknownOwnerWaits() async throws {
        let old = try await Old.chatted()
        defer { old.phone.remove() }
        try Data("{".utf8).write(to: old.phone.url("pending-signout-intent"))
        old.phone.secrets.refusesRead = { $0 == .session }
        var stored = try JSONSerialization.jsonObject(with: Data(contentsOf: old.phone.url(Self.session))) as? [String: Any] ?? [:]
        stored["tokenID"] = nil
        try JSONSerialization.data(withJSONObject: stored).write(to: old.phone.url(Self.session))
        for _ in 0..<(FixedChoices.damagedLedgerRecoveryAttempts + 1) {
            let boot = await old.phone.launch()
            await boot.engine.boot()
            #expect(await boot.engine.session != nil)
            try await Old.quit(boot)
            #expect(old.phone.has("pending-signout-intent") && old.phone.has("messages.sqlite"))
        }
        old.phone.secrets.refusesRead = nil
        let last = await old.phone.launch()
        await last.engine.setActive(true)
        try await eventually("signed out") { await last.engine.session == nil }
        try await Old.quit(last)
        try await Old.quit(old.ben)
    }
}
