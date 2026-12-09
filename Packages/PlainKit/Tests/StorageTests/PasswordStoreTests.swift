import BrowserCore
import Foundation
import Security
import Synchronization
import Testing
@testable import Storage

/// The password store's rules (docs/research/passwords-design.md, "Storage and crypto"). The
/// Keychain itself can't run in a test process (no access group), so these check its attributes
/// as values and the store's behavior over the in-memory Keychain; the real one is checked on
/// the phone (the design's step 5).
struct PasswordStoreTests {
    /// A clock the test moves.
    final class Uptime: Sendable {
        private let start = ContinuousClock.now
        private let offset = Mutex(Duration.zero)
        func advance(_ seconds: TimeInterval) { offset.withLock { $0 += .seconds(seconds) } }
        var now: ContinuousClock.Instant { start + offset.withLock { $0 } }
    }

    let keychain = InMemoryPasswordKeychain()
    let face = ScriptedPasswordAuthenticator()
    let uptime = Uptime()
    let store: PasswordStore

    let site = PasswordSite(url: URL(string: "https://example.com")!)!
    let ada: LoginID
    let grace: LoginID

    init() {
        store = PasswordStore(keychain: keychain, authenticator: face, uptime: { [uptime] in uptime.now })
        ada = LoginID(site: site, username: "ada@example.com")!
        grace = LoginID(site: site, username: "grace@example.com")!
    }

    private func failure<T>(_ body: () async throws -> T) async -> PasswordStoreError? {
        do {
            _ = try await body()
            return nil
        } catch let error as PasswordStoreError {
            return error
        } catch {
            Issue.record("unexpected error \(error)")
            return nil
        }
    }

    // MARK: The Keychain item

    @Test func loginsSyncReadableOnlyWhileUnlockedInTheAppsOwnGroup() {
        let attributes = PasswordKeychainAttributes(accessGroup: "TEAM.dev.example.plain")
        #expect(attributes.synchronizable && FixedChoices.passwordsSyncWithKeychain)
        #expect(attributes.accessible == kSecAttrAccessibleWhenUnlocked)
        for query in [attributes.query(), attributes.query(account: ada.account)] {
            // No query without the group and the sync flag: an item can't land in the default
            // group (the one the extensions share) or outside sync by a forgotten key.
            #expect(query[kSecAttrAccessGroup] as? String == "TEAM.dev.example.plain")
            #expect(query[kSecAttrSynchronizable] as? Bool == true)
            #expect(query[kSecAttrService] as? String == "plain.passwords.v1")
            #expect(query[kSecUseDataProtectionKeychain] as? Bool == true)
            #expect(query[kSecClass] as! CFString == kSecClassGenericPassword)
        }
        #expect(attributes.query(account: ada.account)[kSecAttrAccount] as? String == ada.account)
        #expect(PasswordKeychainAttributes.service != AutoFillKeychainItem.address.service)
    }

    @Test func theValueIsTheDocumentedBytes() throws {
        let plain = PasswordValue(password: SecretText("pw")).encoded()
        #expect(Array(plain) == [0x01, 0x00, 0x02, 0x70, 0x77, 0x00, 0x00])
        let replaced = PasswordValue(password: SecretText("b"), previous: (SecretText("a"), Date(timeIntervalSince1970: 258))).encoded()
        #expect(Array(replaced) == [0x01, 0, 1, 0x62, 0, 1, 0x61, 0, 0, 0, 0, 0, 0, 1, 2])
        let back = try PasswordValue(decoding: replaced)
        #expect(back.password == SecretText("b"))
        #expect(back.previous?.password == SecretText("a"))
        #expect(back.previous?.replacedAt == Date(timeIntervalSince1970: 258))
        // A slice of a larger buffer reads the same.
        let padded = Data([9, 9]) + plain
        #expect(try PasswordValue(decoding: padded[2...]).password == SecretText("pw"))
    }

    @Test func bytesThatAreNotALoginAreRefused() {
        func error(_ bytes: [UInt8]) -> PasswordStoreError? {
            do throws(PasswordStoreError) {
                _ = try PasswordValue(decoding: Data(bytes))
                return nil
            } catch {
                return error
            }
        }
        #expect(error([]) == .damaged)
        #expect(error([0x02, 0, 1, 0x61, 0, 0]) == .newerFormat)
        #expect(error([0x00]) == .newerFormat)
        #expect(error([0x01]) == .damaged)
        #expect(error([0x01, 0, 0, 0, 0]) == .damaged) // an empty password
        #expect(error([0x01, 0, 5, 0x61, 0, 0]) == .damaged) // a length past the end
        #expect(error([0x01, 0, 1, 0x61]) == .damaged) // no previous field
        #expect(error([0x01, 0, 1, 0x61, 0, 0, 0xFF]) == .damaged) // bytes after the end
        #expect(error([0x01, 0, 1, 0x61, 0, 1, 0x62]) == .damaged) // a previous with no date
        // JSON from some other build is not a login either.
        #expect(error(Array(#"{"v":1,"p":"x"}"#.utf8)) == .newerFormat)
    }

    // MARK: Adding and listing

    @Test func aSavedLoginIsListedForItsSiteWithoutReadingAPassword() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        try await store.add(grace, password: SecretText("cobol"))
        let listed = try await store.logins(for: site)
        #expect(listed.map(\.username) == ["ada@example.com", "grace@example.com"])
        #expect(keychain.valueReads.isEmpty)
        #expect(face.asks.isEmpty)
    }

    @Test func aLoginIsOfferedOnItsExactSiteOnly() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        for other in ["https://www.example.com", "https://example.com:8443", "https://example.co", "https://evil.example.com.attacker.test"] {
            let site = PasswordSite(url: URL(string: other)!)!
            #expect(try await store.logins(for: site).isEmpty, "\(other)")
        }
    }

    @Test func addingNeverWritesOverASavedLogin() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        #expect(await failure { try await store.add(ada, password: SecretText("junk")) } == .exists)
        let unlock = try await store.unlock(.fill(ada), reason: "test")
        #expect(try await store.password(for: ada, using: unlock) == SecretText("hunter2"))
    }

    @Test func usernamesThatDifferInAnyScalarAreDifferentLogins() async throws {
        let composed = LoginID(site: site, username: "ren\u{E9}e")!
        let decomposed = LoginID(site: site, username: "rene\u{301}e")!
        try await store.add(composed, password: SecretText("one"))
        try await store.add(decomposed, password: SecretText("two"))
        try await store.add(LoginID(site: site, username: "Ada")!, password: SecretText("three"))
        try await store.add(LoginID(site: site, username: "ada")!, password: SecretText("four"))
        #expect(try await store.logins(for: site).count == 4)
        let unlock = try await store.unlock(.fill(decomposed), reason: "test")
        #expect(try await store.password(for: decomposed, using: unlock) == SecretText("two"))
    }

    @Test func aPasswordPlainCantKeepIsRefused() async {
        #expect(await failure { try await store.add(ada, password: SecretText("")) } == .invalid)
        let long = SecretText(String(repeating: "x", count: FixedChoices.passwordsPasswordMaxBytes + 1))
        #expect(await failure { try await store.add(ada, password: long) } == .invalid)
        #expect(keychain.count == 0)
    }

    @Test func whetherATypedPasswordIsNewsIsAnsweredWithoutLettingItOut() async throws {
        #expect(try await store.saveState(of: ada, password: SecretText("hunter2")) == .new)
        try await store.add(ada, password: SecretText("hunter2"))
        #expect(try await store.saveState(of: ada, password: SecretText("hunter2")) == .same)
        #expect(try await store.saveState(of: ada, password: SecretText("hunter3")) == .differs)
        #expect(face.asks.isEmpty)
    }

    @Test func theLimitIsOnAddingAndNeverHidesOrBlocksWhatIsSaved() async throws {
        // As many as the limit arrived from another device, and one more.
        for index in 0...FixedChoices.passwordsLimit {
            keychain.plant(account: LoginID(site: site, username: "user\(index)")!.account, value: PasswordValue(password: SecretText("p")).encoded())
        }
        #expect(await failure { try await store.add(ada, password: SecretText("hunter2")) } == .full)
        let manage = try await store.unlock(.manage, reason: "test")
        #expect(try await store.allLogins(using: manage).count == FixedChoices.passwordsLimit + 1)
        let first = LoginID(site: site, username: "user0")!
        try await store.replacePassword(of: first, with: SecretText("changed"), using: manage)
        #expect(try await store.password(for: first, using: manage) == SecretText("changed"))
        try await store.delete(first, using: manage)
        try await store.delete(LoginID(site: site, username: "user1")!, using: manage)
        try await store.add(ada, password: SecretText("hunter2"))
    }

    @Test func itemsThisBuildDidNotWriteAreLeftAlone() async throws {
        keychain.plant(account: "something else", value: Data([1, 2, 3]))
        keychain.plant(account: "http://example.com\u{1F}ada", value: Data([1, 2, 3]))
        try await store.add(ada, password: SecretText("hunter2"))
        let manage = try await store.unlock(.manage, reason: "test")
        #expect(try await store.allLogins(using: manage).map(\.id) == [ada])
        #expect(keychain.count == 3)
    }

    // MARK: The lock

    @Test func aPasswordLeavesOnlyAfterTheAsk() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        let unlock = try await store.unlock(.fill(ada), reason: "Fill your password")
        #expect(face.asks == ["Fill your password"])
        #expect(try await store.password(for: ada, using: unlock).reveal() == "hunter2")
    }

    @Test func aFillsUnlockIsUsedUpByItsOneRead() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        let unlock = try await store.unlock(.fill(ada), reason: "test")
        _ = try await store.password(for: ada, using: unlock)
        #expect(await failure { try await store.password(for: ada, using: unlock) } == .locked)
    }

    @Test func aCopiedUnlockIsWorthOneReadAmongAllItsCopies() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        let unlock = try await store.unlock(.fill(ada), reason: "test")
        let reads = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<24 {
                group.addTask { [store, ada] in (try? await store.password(for: ada, using: unlock)) != nil }
            }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(reads == 1)
    }

    @Test func aFillsUnlockIsForItsLoginAlone() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        try await store.add(grace, password: SecretText("cobol"))
        let unlock = try await store.unlock(.fill(ada), reason: "test")
        #expect(await failure { try await store.password(for: grace, using: unlock) } == .locked)
        // And the wrong use used it up.
        #expect(await failure { try await store.password(for: ada, using: unlock) } == .locked)
    }

    @Test func aFillsUnlockOpensNothingElse() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        for attempt in 0..<5 {
            let unlock = try await store.unlock(.fill(ada), reason: "test")
            let refused: PasswordStoreError?
            switch attempt {
            case 0: refused = await failure { try await store.allLogins(using: unlock) }
            case 1: refused = await failure { try await store.delete(ada, using: unlock) }
            case 2: refused = await failure { try await store.replacePassword(of: ada, with: SecretText("junk"), using: unlock) }
            case 3: refused = await failure { try await store.rename(ada, to: "eve", using: unlock) }
            default: refused = await failure { try await store.replacedPassword(for: ada, using: unlock) }
            }
            #expect(refused == .locked, "attempt \(attempt)")
        }
        #expect(try await store.saveState(of: ada, password: SecretText("hunter2")) == .same)
    }

    @Test func aChangesUnlockReplacesOnceAndReadsNothing() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        let read = try await store.unlock(.change(ada), reason: "test")
        #expect(await failure { try await store.password(for: ada, using: read) } == .locked)
        let change = try await store.unlock(.change(ada), reason: "test")
        try await store.replacePassword(of: ada, with: SecretText("hunter3"), using: change)
        #expect(await failure { try await store.replacePassword(of: ada, with: SecretText("hunter4"), using: change) } == .locked)
        #expect(try await store.saveState(of: ada, password: SecretText("hunter3")) == .same)
    }

    @Test func aFillsUnlockDiesInSeconds() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        let unlock = try await store.unlock(.fill(ada), reason: "test")
        uptime.advance(FixedChoices.passwordsFillUnlockLifetime + 1)
        #expect(await failure { try await store.password(for: ada, using: unlock) } == .locked)
        #expect(FixedChoices.passwordsFillUnlockLifetime <= 10)
    }

    @Test func theScreensUnlockLastsWhileUsedButNotForever() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        let manage = try await store.unlock(.manage, reason: "test")
        let step = FixedChoices.passwordsManageUnlockLifetime - 30
        var elapsed: TimeInterval = 0
        while elapsed + step < FixedChoices.passwordsManageUnlockCeiling {
            uptime.advance(step)
            elapsed += step
            #expect(try await store.allLogins(using: manage).count == 1)
        }
        // Used all along, and still over at the ceiling.
        uptime.advance(step)
        #expect(await failure { try await store.allLogins(using: manage) } == .locked)
    }

    @Test func theScreensUnlockDiesWhenLeftAlone() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        let manage = try await store.unlock(.manage, reason: "test")
        uptime.advance(FixedChoices.passwordsManageUnlockLifetime + 1)
        #expect(await failure { try await store.password(for: ada, using: manage) } == .locked)
    }

    @Test func lockingEndsEveryUnlock() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        let fill = try await store.unlock(.fill(ada), reason: "test")
        let manage = try await store.unlock(.manage, reason: "test")
        await store.lock()
        #expect(await failure { try await store.password(for: ada, using: fill) } == .locked)
        #expect(await failure { try await store.allLogins(using: manage) } == .locked)
    }

    @Test func aYesThatArrivesAfterALockOpensNothing() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        // Plain goes to the background while Face ID is on screen.
        face.set(beforeAnswer: { [store] in await store.lock() })
        #expect(await failure { try await store.unlock(.manage, reason: "test") } == .cancelled)
        #expect(await failure { try await store.unlock(.fill(ada), reason: "test") } == .cancelled)
    }

    @Test func aNoOpensNothing() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        face.set(answer: .failure(.cancelled))
        #expect(await failure { try await store.unlock(.fill(ada), reason: "test") } == .cancelled)
        face.set(answer: .failure(.notAuthenticated))
        #expect(await failure { try await store.unlock(.manage, reason: "test") } == .notAuthenticated)
    }

    @Test func anUnlockTheStoreDidNotMakeOpensNothing() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        for purpose in [PasswordUnlock.Purpose.fill(ada), .manage] {
            let forged = PasswordUnlock.mint(purpose)
            #expect(await failure { try await store.password(for: ada, using: forged) } == .locked)
        }
        // Nor does one from another store.
        let other = PasswordStore(keychain: InMemoryPasswordKeychain(), authenticator: ScriptedPasswordAuthenticator())
        let foreign = try await other.unlock(.manage, reason: "test")
        #expect(await failure { try await store.allLogins(using: foreign) } == .locked)
    }

    @Test func nobodyIsAskedForALoginThatIsNotThere() async {
        #expect(await failure { try await store.unlock(.fill(ada), reason: "test") } == .notFound)
        #expect(await failure { try await store.unlock(.change(ada), reason: "test") } == .notFound)
        #expect(face.asks.isEmpty)
    }

    @Test func aLoginDeletedWhileTheAskWasUpIsNotFound() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        let unlock = try await store.unlock(.fill(ada), reason: "test")
        _ = try keychain.delete(account: ada.account) // gone on another device, synced here
        #expect(await failure { try await store.password(for: ada, using: unlock) } == .notFound)
    }

    // MARK: No passcode

    @Test func withoutAPasscodeNothingIsKeptListedOrRead() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        let manage = try await store.unlock(.manage, reason: "test")
        face.set(hasPasscode: false)
        #expect(FixedChoices.passwordsNeedPasscode)
        #expect(await store.isAvailable() == false)
        #expect(try await store.logins(for: site).isEmpty)
        #expect(await failure { try await store.add(grace, password: SecretText("cobol")) } == .noPasscode)
        #expect(await failure { try await store.saveState(of: ada, password: SecretText("hunter2")) } == .noPasscode)
        #expect(await failure { try await store.unlock(.fill(ada), reason: "test") } == .noPasscode)
        #expect(await failure { try await store.unlock(.manage, reason: "test") } == .noPasscode)
        // An unlock from when there was one opens nothing now.
        #expect(await failure { try await store.password(for: ada, using: manage) } == .noPasscode)
        #expect(await failure { try await store.allLogins(using: manage) } == .noPasscode)
        #expect(face.asks == ["test"])
    }

    // MARK: Replacing, renaming, deleting

    @Test func aReplacedPasswordIsKeptOneStepBack() async throws {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let store = PasswordStore(keychain: keychain, authenticator: face, today: { day })
        try await store.add(ada, password: SecretText("first"))
        let manage = try await store.unlock(.manage, reason: "test")
        #expect(try await store.replacedPassword(for: ada, using: manage) == nil)
        try await store.replacePassword(of: ada, with: SecretText("second"), using: manage)
        #expect(try await store.password(for: ada, using: manage) == SecretText("second"))
        let previous = try #require(try await store.replacedPassword(for: ada, using: manage))
        #expect(previous.password == SecretText("first"))
        #expect(previous.replacedAt == day)
        try await store.replacePassword(of: ada, with: SecretText("third"), using: manage)
        #expect(try await store.replacedPassword(for: ada, using: manage)?.password == SecretText("second"))
    }

    @Test func theSamePasswordAgainWritesNothing() async throws {
        try await store.add(ada, password: SecretText("first"))
        let before = keychain.rawValue(account: ada.account)
        let manage = try await store.unlock(.manage, reason: "test")
        try await store.replacePassword(of: ada, with: SecretText("first"), using: manage)
        #expect(keychain.rawValue(account: ada.account) == before)
        #expect(try await store.replacedPassword(for: ada, using: manage) == nil)
    }

    @Test func replacingNeedsALoginAndAPasswordPlainCanKeep() async throws {
        let manage = try await store.unlock(.manage, reason: "test")
        #expect(await failure { try await store.replacePassword(of: ada, with: SecretText("x"), using: manage) } == .notFound)
        try await store.add(ada, password: SecretText("first"))
        #expect(await failure { try await store.replacePassword(of: ada, with: SecretText(""), using: manage) } == .invalid)
        #expect(try await store.password(for: ada, using: manage) == SecretText("first"))
    }

    @Test func renamingIsOneWriteAndKeepsEverything() async throws {
        try await store.add(ada, password: SecretText("first"))
        let manage = try await store.unlock(.manage, reason: "test")
        try await store.replacePassword(of: ada, with: SecretText("second"), using: manage)
        let renamed = try await store.rename(ada, to: " countess@example.com ", using: manage)
        #expect(renamed.username == "countess@example.com")
        #expect(try await store.allLogins(using: manage).map(\.id) == [renamed])
        #expect(try await store.password(for: renamed, using: manage) == SecretText("second"))
        #expect(try await store.replacedPassword(for: renamed, using: manage)?.password == SecretText("first"))
        #expect(try await store.rename(renamed, to: "countess@example.com", using: manage) == renamed)
    }

    @Test func renamingOntoAnotherLoginChangesNothing() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        try await store.add(grace, password: SecretText("cobol"))
        let manage = try await store.unlock(.manage, reason: "test")
        #expect(await failure { try await store.rename(ada, to: grace.username, using: manage) } == .exists)
        #expect(await failure { try await store.rename(ada, to: "bad\nname", using: manage) } == .invalid)
        #expect(await failure { try await store.rename(LoginID(site: site, username: "nobody")!, to: "x", using: manage) } == .notFound)
        #expect(try await store.password(for: ada, using: manage) == SecretText("hunter2"))
        #expect(try await store.password(for: grace, using: manage) == SecretText("cobol"))
    }

    @Test func deletingRemovesTheLogin() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        let manage = try await store.unlock(.manage, reason: "test")
        try await store.delete(ada, using: manage)
        #expect(try await store.logins(for: site).isEmpty)
        #expect(keychain.count == 0)
        #expect(await failure { try await store.delete(ada, using: manage) } == .notFound)
    }

    // MARK: Forms this build can't read

    @Test func aNewerPlainsLoginIsListedNeverFilledNeverWrittenOver() async throws {
        let newer = Data([0x02, 0xAA, 0xBB])
        keychain.plant(account: ada.account, value: newer)
        #expect(try await store.logins(for: site).map(\.id) == [ada])
        // Refused before anyone is asked.
        #expect(await failure { try await store.unlock(.fill(ada), reason: "test") } == .newerFormat)
        #expect(await failure { try await store.unlock(.change(ada), reason: "test") } == .newerFormat)
        #expect(face.asks.isEmpty)
        #expect(await failure { try await store.saveState(of: ada, password: SecretText("x")) } == .newerFormat)
        #expect(await failure { try await store.add(ada, password: SecretText("x")) } == .exists)
        let manage = try await store.unlock(.manage, reason: "test")
        #expect(await failure { try await store.password(for: ada, using: manage) } == .newerFormat)
        #expect(await failure { try await store.replacePassword(of: ada, with: SecretText("x"), using: manage) } == .newerFormat)
        #expect(await failure { try await store.rename(ada, to: "countess", using: manage) } == .newerFormat)
        #expect(keychain.rawValue(account: ada.account) == newer)
        #expect(try await store.allLogins(using: manage).map(\.id) == [ada])
    }

    @Test func aDamagedItemIsNeverWrittenOverBlind() async throws {
        let damaged = Data([0x01, 0x00])
        keychain.plant(account: ada.account, value: damaged)
        let manage = try await store.unlock(.manage, reason: "test")
        #expect(await failure { try await store.password(for: ada, using: manage) } == .damaged)
        #expect(await failure { try await store.replacePassword(of: ada, with: SecretText("x"), using: manage) } == .damaged)
        #expect(keychain.rawValue(account: ada.account) == damaged)
        // The user can still delete it.
        try await store.delete(ada, using: manage)
    }

    // MARK: Failures

    @Test func aKeychainFailureIsReportedAndChangesNothing() async throws {
        try await store.add(ada, password: SecretText("hunter2"))
        keychain.failNext(status: errSecInteractionNotAllowed)
        #expect(await failure { try await store.logins(for: site) } == .keychain(errSecInteractionNotAllowed))
        keychain.failNext(status: errSecNotAvailable)
        #expect(await failure { try await store.add(grace, password: SecretText("cobol")) } == .keychain(errSecNotAvailable))
        #expect(try await store.logins(for: site).map(\.id) == [ada])
    }

    @Test func errorsTellNothing() {
        let all: [PasswordStoreError] = [.cancelled, .notAuthenticated, .noPasscode, .locked, .notFound, .exists, .full, .invalid, .newerFormat, .damaged, .keychain(-25300)]
        for error in all {
            let text = "\(error) \(String(reflecting: error)) \(error.localizedDescription)"
            #expect(!text.contains("example.com") && !text.contains("hunter2"))
        }
    }

    @Test func anIsolatedRunNeverGetsTheRealKeychain() async throws {
        let store = PasswordStore.make(accessGroup: "TEAM.dev.example.plain", isolated: true)
        try await store.add(ada, password: SecretText("hunter2"))
        let unlock = try await store.unlock(.fill(ada), reason: "test")
        #expect(try await store.password(for: ada, using: unlock) == SecretText("hunter2"))
        // Another isolated store shares nothing with it.
        #expect(try await PasswordStore.make(accessGroup: "TEAM.dev.example.plain", isolated: true).logins(for: site).isEmpty)
    }
}
