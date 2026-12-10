import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Owner always gets one more (auth §7.8): the token of this phone's session that
/// the first Start Fresh of a run ended is kept, as a secret, through signing in again, and sent
/// with this phone's next Start Fresh, so the server can allow one more a day to the phone that
/// was the account's before the run.
@Suite(.serialized)
struct ResetProofTests {
    static let base = URL(string: "https://fake.invalid")!

    /// Ana's phone (its own iCloud Keychain) signed up, and a phone on another Apple Account at
    /// the choice: it lacks the key.
    func phones(_ server: FakeServer) async throws -> (old: TestDevice, new: TestDevice) {
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await old.signUp(name: "ana", handle: "ana")
        let new = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore(), keyWait: 0.1)
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        return (old, new)
    }

    /// The account's proofs a device keeps, by their items.
    func proofs(_ device: TestDevice, _ account: ID16) throws -> [Data] {
        try device.secrets.resetProofNames().filter { $0.account == account }.compactMap { try device.secrets.read(.resetProof($0)) }
    }

    /// The old phone hears that its session ended.
    func signedOut(_ phone: TestDevice) async throws {
        _ = try? await phone.engine.banRule()
        try await eventually("sign in again") { await phone.probe.account == .signInAgain }
    }

    @Test func aProofIsKeptThroughSignInAgainAndSentWithStartFresh() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        // The run's first Start Fresh, elsewhere: the old phone is told to keep its token.
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        #expect(await server.replaceEnded == [nil], "a phone with no proof sends no list")
        try await signedOut(old)
        #expect(try proofs(old, account) == [oldToken])
        // Kept as a secret: this device only, the app's own group, never synced; readable after
        // the first unlock, so a locked phone that hears of the end keeps it.
        let name = try #require(try old.secrets.resetProofNames().first)
        let item = SecretItem.resetProof(name)
        #expect(item.group == .appOnly && item.accessibility == .afterFirstUnlockThisDeviceOnly && !item.synchronizable)

        // Signed in again, the old phone lacks the new key and starts fresh itself, with the proof.
        await server.setProofOnReplace(false)
        try await old.engine.signInForDevelopment(name: "ana")
        try await eventually("the old phone's ask") { await old.probe.setupStep == .keyMissing }
        #expect(try proofs(old, account) == [oldToken], "signing in again keeps the proof")
        try await old.engine.replaceAccountKey()
        #expect(await server.replaceEnded.last == .some([Base64URL.encode(oldToken)]))
    }

    @Test func aSessionEndedWithoutProofKeepsNothing() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        try await new.engine.replaceAccountKey()
        try await signedOut(old)
        #expect(try old.secrets.resetProofNames().isEmpty)
        _ = account
    }

    /// The Keychain refused the proof when the session ended (a locked phone, say): the next
    /// start keeps it from the ended token, and so does signing in again, before that token goes.
    @Test func aProofTheKeychainRefusedIsKeptLater() async throws {
        for retry in ["start", "sign-in"] {
            let server = FakeServer()
            let (old, new) = try await phones(server)
            let account = try #require(ID16(uuidString: await old.accountID))
            let oldToken = try #require(try old.secrets.read(.session))
            old.secrets.refusesWrite = { if case .resetProof = $0 { true } else { false } }
            await server.setProofOnReplace(true)
            try await new.engine.replaceAccountKey()
            try await signedOut(old)
            #expect(try old.secrets.resetProofNames().isEmpty)
            old.secrets.refusesWrite = nil
            if retry == "start" {
                await old.engine.checkEndedAccount()
            } else {
                try await old.engine.signInForDevelopment(name: "ana")
            }
            #expect(try proofs(old, account) == [oldToken], "kept at the \(retry)")
        }
    }

    /// Neither the proof nor the ended credential could be written: the session's own item keeps
    /// the token, and signing in again keeps the proof from it before replacing it.
    @Test func aTokenNoCopyTookStaysWhereItWas() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        old.secrets.refusesWrite = { item in
            switch item {
            case .resetProof, .endedSession: true
            default: false
            }
        }
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        try await signedOut(old)
        #expect(try old.secrets.read(.session) == oldToken, "the only copy stays")
        old.secrets.refusesWrite = nil
        try await old.engine.signInForDevelopment(name: "ana")
        #expect(try proofs(old, account) == [oldToken])
        #expect(try old.secrets.read(.session) != oldToken)
    }

    /// Signing in again cannot read the pending proof's token: the sign-in fails and changes
    /// nothing; once the Keychain answers, it keeps the proof and signs in.
    @Test func aSignInThatCannotReadThePendingProofFails() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        old.secrets.refusesWrite = { if case .resetProof = $0 { true } else { false } }
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        try await signedOut(old)
        old.secrets.refusesWrite = nil
        old.secrets.refusesRead = { $0 == .endedSession }
        await #expect(throws: MessagesError.server(code: "keychain")) { try await old.engine.signInForDevelopment(name: "ana") }
        #expect(await old.probe.account == .signInAgain)
        old.secrets.refusesRead = nil
        try await old.engine.signInForDevelopment(name: "ana")
        #expect(try proofs(old, account) == [oldToken])
    }

    /// Sign Out while a proof is pending: kept before the erase, or, with the Keychain still
    /// refusing it, held as a pending sign-out whose answer keeps it later.
    @Test func signOutKeepsAPendingProof() async throws {
        for keychainBack in [true, false] {
            let server = FakeServer()
            let (old, new) = try await phones(server)
            let account = try #require(ID16(uuidString: await old.accountID))
            let oldToken = try #require(try old.secrets.read(.session))
            old.secrets.refusesWrite = { if case .resetProof = $0 { true } else { false } }
            await server.setProofOnReplace(true)
            try await new.engine.replaceAccountKey()
            try await signedOut(old)
            if keychainBack { old.secrets.refusesWrite = nil }
            await old.engine.signOut()
            if !keychainBack {
                #expect(try old.secrets.resetProofNames().isEmpty)
                old.secrets.refusesWrite = nil
                await old.engine.retryPendingSignOut()
            }
            #expect(try proofs(old, account) == [oldToken], "Keychain back: \(keychainBack)")
        }
    }

    /// Every Start Fresh request carries the same proofs, a repeat after a lost answer too.
    @Test func everySendCarriesTheSameProofs() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let oldToken = try #require(try old.secrets.read(.session))
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        try await signedOut(old)
        await server.setProofOnReplace(false)
        try await old.engine.signInForDevelopment(name: "ana")
        try await eventually("the old phone's ask") { await old.probe.setupStep == .keyMissing }
        await server.loseAnswer("/v1/account/identity/replace", times: 1)
        _ = try? await old.engine.replaceAccountKey()
        _ = try? await old.engine.replaceAccountKey()
        let sent = await server.replaceEnded.dropFirst()
        #expect(!sent.isEmpty)
        #expect(sent.allSatisfy { $0 == [Base64URL.encode(oldToken)] })
    }

 (Sign Out before the phone heard, or a deleted
    /// install's session): its sign-out's answer carries the proof and the account, kept before
    /// the token goes.
    @Test func aPendingSignOutKeepsItsProof() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        let directory = FileManager.default.temporaryDirectory.appending(path: "reset-proof-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let other = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", directory: directory, cloud: InMemorySecretStore())
        let id = try #require(PendingSignOuts.id(of: oldToken))
        try other.secrets.write(.signOutToken(id), oldToken)
        try PendingSignOuts.write([id], in: directory)
        await other.engine.retryPendingSignOut()
        #expect(try proofs(other, account) == [oldToken])
        #expect(PendingSignOuts.read(in: directory).isEmpty)
    }

    @Test func anotherAccountsSignInForgetsTheProofs() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        try await signedOut(old)
        #expect(try old.secrets.resetProofNames().count == 1)
        // Someone else's account on this phone: kept while the person decides, gone once they
        // choose it.
        await #expect(throws: MessagesError.differentAccount) { try await old.engine.signInForDevelopment(name: "ben") }
        #expect(try old.secrets.resetProofNames().count == 1)
        try await old.engine.confirmAccountSwitch()
        #expect(try old.secrets.resetProofNames().isEmpty)
    }

    @Test func deleteAccountForgetsTheProofs() async throws {
        let store = InMemorySecretStore()
        let account = ID16.random(), other = ID16.random()
        try store.keepResetProof(Crypto.random32(), account: account, nowMs: 1_000)
        try store.keepResetProof(Crypto.random32(), account: other, nowMs: 2_000)
        try store.deleteEverything(account: account)
        #expect(try store.resetProofNames().isEmpty)
    }

    @Test func theProofsAreCappedAtEightAndNinetyDays() async throws {
        let store = InMemorySecretStore()
        let account = ID16.random()
        let day: UInt64 = 86_400_000
        let oldest = Crypto.random32()
        try store.keepResetProof(oldest, account: account, nowMs: 1 * day)
        var tokens: [Data] = []
        for i in 0..<8 {
            let t = Crypto.random32()
            tokens.append(t)
            try store.keepResetProof(t, account: account, nowMs: (2 + UInt64(i)) * day)
        }
        // Nine kept: the oldest went, the newest is first.
        #expect(try store.resetProofs(account, nowMs: 10 * day) == tokens.reversed())
        // The same token again is kept once.
        try store.keepResetProof(tokens[7], account: account, nowMs: 20 * day)
        #expect(try store.resetProofNames().count == 8)
        // Ninety days on, reading alone drops every older one.
        #expect(try store.resetProofs(account, nowMs: 101 * day).isEmpty)
        #expect(try store.resetProofNames().isEmpty)
        // And keeping one again first drops what expired, even the same token.
        let late = Crypto.random32()
        try store.keepResetProof(late, account: account, nowMs: 101 * day)
        try store.keepResetProof(late, account: account, nowMs: 200 * day)
        #expect(try store.resetProofs(account, nowMs: 200 * day) == [late])
        #expect(try store.resetProofNames().map(\.keptAtMs) == [200 * day])
        // Not in an extension's reach.
        #expect(throws: SecretStoreError.appOnly) { try store.view(as: .appExtension).resetProofNames() }
    }

    @Test func aProofsNameReadsBack() throws {
        let name = ResetProofName(account: ID16.random(), keptAtMs: 1_765_000_000_000, id: ID16.random())
        #expect(ResetProofName(itemName: SecretItem.resetProof(name).account) == name)
        #expect(ResetProofName(itemName: "kept-account-key.00") == nil)
    }
}
