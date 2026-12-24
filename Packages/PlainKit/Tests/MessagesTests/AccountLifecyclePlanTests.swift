import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Unit tests of `AccountLifecycle.plan` / `AccountLifecycle.owed`, explicit regression tests for
/// review round 25 findings 1-7, and a 40-seed property test driving the shared `AccountLifecycle.run`
/// executor over `InMemorySecretStore`, `ResetProofVault`, and a model server with per-operation
/// faults, mid-operation crashes with volatile state rebuilt, deterministic overlapping runs, and
/// an independent I4 oracle (docs/messages-auth.md §7.8).
@Suite struct AccountLifecyclePlanTests {
    static let a = ID16(Data(repeating: 0xA1, count: 16))!
    static let b = ID16(Data(repeating: 0xB2, count: 16))!
    static let t1 = ID16(Data(repeating: 0x11, count: 16))!
    static let t2 = ID16(Data(repeating: 0x22, count: 16))!
    static let t3 = ID16(Data(repeating: 0x33, count: 16))!
    static let t4 = ID16(Data(repeating: 0x44, count: 16))!

    // MARK: Unit tests of `plan` and `owed`

    @Test func signInPlansEnsureHeldAndWriteBeforeReleaseAndForget() {
        let state = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            checkTokenID: Self.t2,
            vault: [Self.t3: .init(.proof, Self.b)],
            sessionEpoch: 4
        )
        let steps = AccountLifecycle.plan(state, .signIn(account: Self.a, tokenID: Self.t4))
        #expect(steps == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.ensureHeld(Self.t2), onFailure: .abort),
            .init(.checkJoinedKeyNotes(account: Self.a), onFailure: .abort),
            .init(.writeSession(account: Self.a, tokenID: Self.t4, expectedEpoch: 4), onFailure: .abort),
            .init(.releaseCheck(expectedTokenID: Self.t2, expectedEpoch: 5), onFailure: .continueAndOwe),
            .init(.forget(except: Self.a, expectedEpoch: 5), onFailure: .continueAndOwe),
        ])
        let writeIdx = steps.firstIndex { $0.step == .writeSession(account: Self.a, tokenID: Self.t4, expectedEpoch: 4) }!
        let releaseIdx = steps.firstIndex { $0.step == .releaseCheck(expectedTokenID: Self.t2, expectedEpoch: 5) }!
        let forgetIdx = steps.firstIndex { $0.step == .forget(except: Self.a, expectedEpoch: 5) }!
        let ensure1Idx = steps.firstIndex { $0.step == .ensureHeld(Self.t1) }!
        let ensure2Idx = steps.firstIndex { $0.step == .ensureHeld(Self.t2) }!
        #expect(ensure1Idx < writeIdx)
        #expect(ensure2Idx < writeIdx)
        #expect(writeIdx < releaseIdx)
        #expect(writeIdx < forgetIdx)
    }

    @Test func signInRefusesDifferentAccountWithoutConfirmSwitch() {
        let state = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1
        )
        #expect(AccountLifecycle.plan(state, .signIn(account: Self.b, tokenID: Self.t2)).isEmpty)
    }

    @Test func confirmSwitchErasesOnlyAfterEnsureHeldAndForgetsOnlyAfterWriteSession() {
        let state = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            checkTokenID: Self.t2,
            vault: [Self.t3: .init(.proof, Self.a)],
            sessionEpoch: 2
        )
        let expectedErase = AccountLifecycle.EraseExpectation(
            account: Self.a,
            sessionItemTokenID: Self.t1,
            sessionFileTokenID: Self.t1,
            sessionEpoch: 2
        )
        let steps = AccountLifecycle.plan(state, .confirmSwitch(to: Self.b, tokenID: Self.t4))
        #expect(steps == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.ensureHeld(Self.t2), onFailure: .abort),
            .init(.erase(deleteAccountKey: false, expected: expectedErase), onFailure: .abort),
            .init(.checkJoinedKeyNotes(account: Self.b), onFailure: .abort),
            .init(.writeSession(account: Self.b, tokenID: Self.t4, expectedEpoch: 3), onFailure: .abort),
            .init(.releaseCheck(expectedTokenID: Self.t2, expectedEpoch: 4), onFailure: .continueAndOwe),
            .init(.forget(except: Self.b, expectedEpoch: 4), onFailure: .continueAndOwe),
        ])
    }

    @Test func confirmSwitchFromLiveSessionKeepsOldTokenPendingBeforeEraseAndWriteSession() {
        let state = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            checkTokenID: Self.t2,
            vault: [Self.t3: .init(.proof, Self.a)],
            sessionEpoch: 2
        )
        let expectedErase = AccountLifecycle.EraseExpectation(
            account: Self.a,
            sessionItemTokenID: Self.t1,
            sessionFileTokenID: Self.t1,
            sessionEpoch: 2
        )
        let steps = AccountLifecycle.plan(state, .confirmSwitch(to: Self.b, tokenID: Self.t4))
        #expect(steps == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.ensureHeld(Self.t2), onFailure: .abort),
            .init(.keepPending(Self.t1), onFailure: .abort),
            .init(.erase(deleteAccountKey: false, expected: expectedErase), onFailure: .abort),
            .init(.checkJoinedKeyNotes(account: Self.b), onFailure: .abort),
            .init(.writeSession(account: Self.b, tokenID: Self.t4, expectedEpoch: 3), onFailure: .abort),
            .init(.releaseCheck(expectedTokenID: Self.t2, expectedEpoch: 4), onFailure: .continueAndOwe),
            .init(.forget(except: Self.b, expectedEpoch: 4), onFailure: .continueAndOwe),
        ])
        let ensureIdx = steps.firstIndex { $0 == .init(.ensureHeld(Self.t1), onFailure: .abort) }!
        let keepIdx = steps.firstIndex { $0 == .init(.keepPending(Self.t1), onFailure: .abort) }!
        let eraseIdx = steps.firstIndex { $0 == .init(.erase(deleteAccountKey: false, expected: expectedErase), onFailure: .abort) }!
        let writeIdx = steps.firstIndex { $0 == .init(.writeSession(account: Self.b, tokenID: Self.t4, expectedEpoch: 3), onFailure: .abort) }!
        #expect(ensureIdx < keepIdx)
        #expect(keepIdx < eraseIdx)
        #expect(eraseIdx < writeIdx)
    }

    @Test func signOutProtectsTokensBeforeKeepPendingEraseAndReleaseCheck() {
        let liveState = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            checkTokenID: Self.t2,
            sessionEpoch: 7
        )
        let liveErase = AccountLifecycle.EraseExpectation(
            account: Self.a,
            sessionItemTokenID: Self.t1,
            sessionFileTokenID: Self.t1,
            sessionEpoch: 7
        )
        #expect(AccountLifecycle.plan(liveState, .signOut) == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.ensureHeld(Self.t2), onFailure: .abort),
            .init(.revalidateErase(expected: liveErase), onFailure: .abort),
            .init(.keepPending(Self.t1), onFailure: .abort),
            .init(.erase(deleteAccountKey: false, expected: liveErase, checkSessionItem: false), onFailure: .continueAndOwe),
            .init(.releaseCheck(expectedTokenID: Self.t2, expectedEpoch: 8), onFailure: .continueAndOwe),
        ])

        let invalidState = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: false),
            sessionItemTokenID: Self.t1,
            checkTokenID: Self.t1,
            sessionEpoch: 3
        )
        let invalidErase = AccountLifecycle.EraseExpectation(
            account: Self.a,
            sessionItemTokenID: Self.t1,
            sessionFileTokenID: Self.t1,
            sessionEpoch: 3
        )
        #expect(AccountLifecycle.plan(invalidState, .signOut) == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.revalidateErase(expected: invalidErase), onFailure: .abort),
            .init(.erase(deleteAccountKey: false, expected: invalidErase, checkSessionItem: false), onFailure: .abort),
            .init(.releaseCheck(expectedTokenID: Self.t1, expectedEpoch: 4), onFailure: .continueAndOwe),
        ])
    }

    @Test func signOutRevalidatesBeforeKeepPendingAndNeverAbortsAfterCommit() {
        let state = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            checkTokenID: Self.t2,
            sessionEpoch: 7
        )
        let expected = AccountLifecycle.EraseExpectation(
            account: Self.a,
            sessionItemTokenID: Self.t1,
            sessionFileTokenID: Self.t1,
            sessionEpoch: 7
        )
        let steps = AccountLifecycle.plan(state, .signOut)
        let revalidateIdx = steps.firstIndex { $0 == .init(.revalidateErase(expected: expected), onFailure: .abort) }
        let keepPendingIdx = steps.firstIndex { $0 == .init(.keepPending(Self.t1), onFailure: .abort) }
        #expect(revalidateIdx != nil)
        #expect(keepPendingIdx != nil)
        if let revalidateIdx, let keepPendingIdx {
            #expect(revalidateIdx < keepPendingIdx)
            let afterCommit = steps[(keepPendingIdx + 1)...]
            #expect(!afterCommit.isEmpty)
            // Nothing after `.keepPending` may abort Sign Out or re-read `.session`.
            #expect(afterCommit.allSatisfy { $0.policy == .continueAndOwe })
            #expect(!afterCommit.contains { planned in
                switch planned.step {
                case .revalidateErase:
                    true
                case .erase(_, _, let checkSessionItem, _):
                    checkSessionItem
                default:
                    false
                }
            })
        }
    }

    @Test func deleteAccountRecordsPendingDeleteBeforeErase() {
        let state = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            sessionEpoch: 5
        )
        let expectedErase = AccountLifecycle.EraseExpectation(
            account: Self.a,
            sessionItemTokenID: Self.t1,
            sessionFileTokenID: Self.t1,
            sessionEpoch: 5
        )
        let steps = AccountLifecycle.plan(state, .deleteAccount(account: Self.a, askedGeneration: 5))
        #expect(steps == [
            .init(.recordPendingDelete(account: Self.a, scope: .wholeVault, localErased: false, expectedEpoch: 5), onFailure: .abort),
            .init(.erase(deleteAccountKey: true, expected: expectedErase, pendingDeleteAccounts: [Self.a]), onFailure: .continueAndOwe),
            .init(.deleteEverything(account: Self.a, scope: .wholeVault), onFailure: .continueAndOwe),
        ])
        // When the session is absent or belongs to another generation (F1), Delete Account plans
        // only account-scoped debt (`localErased = true`) and secret cleanup, never `.erase`.
        #expect(AccountLifecycle.plan(AccountLifecycle.State(), .deleteAccount(account: Self.a, askedGeneration: 5)) == [
            .init(.recordPendingDelete(account: Self.a, scope: .accountOnly, localErased: true, expectedEpoch: nil), onFailure: .abort),
            .init(.deleteEverything(account: Self.a, scope: .accountOnly), onFailure: .continueAndOwe),
        ])

        // Crash between `.recordPendingDelete` and `.erase`: `owed` plans `.erase` before `.deleteEverything`.
        var interrupted = state
        interrupted.pendingDeletes = [Self.a: .init(scope: .wholeVault)]
        let owed = AccountLifecycle.owed(interrupted)
        let eraseIdx = owed.firstIndex { $0.step == .erase(deleteAccountKey: true, expected: expectedErase, pendingDeleteAccounts: [Self.a]) }
        let deleteIdx = owed.firstIndex { $0.step == .deleteEverything(account: Self.a, scope: .wholeVault) }
        #expect(eraseIdx != nil)
        #expect(deleteIdx != nil)
        if let eraseIdx, let deleteIdx {
            #expect(eraseIdx < deleteIdx)
        }
    }

    @Test func writeSessionScopesPendingDeletesBeforeWritingSession() {
        let withWholeVault = AccountLifecycle.State(
            session: nil,
            pendingDeletes: [Self.a: .init(scope: .wholeVault, localErased: true, secretsDeleted: false)],
            sessionEpoch: 1
        )
        let signInSteps = AccountLifecycle.plan(withWholeVault, .signIn(account: Self.b, tokenID: Self.t2))
        let scopeIdx = signInSteps.firstIndex { $0 == .init(.scopePendingDeletes, onFailure: .abort) }
        let writeIdx = signInSteps.firstIndex { $0.step == .writeSession(account: Self.b, tokenID: Self.t2, expectedEpoch: 1) }
        #expect(scopeIdx != nil)
        #expect(writeIdx != nil)
        if let scopeIdx, let writeIdx {
            #expect(scopeIdx < writeIdx)
        }

        // Switching accounts finishes any pending folder erase before `.scopePendingDeletes` and
        // `.writeSession`, so a failed erase never downgrades `.wholeVault` prematurely.
        let switchState = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            pendingDeletes: [Self.a: .init(scope: .wholeVault)],
            localFiles: .init(sessionFilePresent: true, sessionFileAccount: Self.a, storeFilesPresent: true),
            sessionEpoch: 2
        )
        let switchSteps = AccountLifecycle.plan(switchState, .confirmSwitch(to: Self.b, tokenID: Self.t2))
        let swScopeIdx = switchSteps.firstIndex { $0 == .init(.scopePendingDeletes, onFailure: .abort) }
        let swEraseIdx = switchSteps.firstIndex { if case .erase = $0.step { true } else { false } }
        let swWriteIdx = switchSteps.firstIndex { $0.step == .writeSession(account: Self.b, tokenID: Self.t2, expectedEpoch: 3) }
        #expect(swScopeIdx != nil && swEraseIdx != nil && swWriteIdx != nil)
        if let swScopeIdx, let swEraseIdx, let swWriteIdx {
            #expect(swEraseIdx < swScopeIdx)
            #expect(swScopeIdx < swWriteIdx)
        }

        // Already account-scoped pending deletes need no `.scopePendingDeletes`.
        let alreadyScoped = AccountLifecycle.State(
            session: nil,
            pendingDeletes: [Self.a: .init(scope: .accountOnly, localErased: true, secretsDeleted: false)],
            sessionEpoch: 1
        )
        let scopedSignIn = AccountLifecycle.plan(alreadyScoped, .signIn(account: Self.b, tokenID: Self.t2))
        #expect(!scopedSignIn.contains { $0.step == .scopePendingDeletes })
    }

    @Test func unknownFactAbortsEveryDestructiveEventPlan() {
        let baseSession = AccountLifecycle.State.Session(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true)
        let abortPlan: [AccountLifecycle.PlannedStep] = [.init(.fail(.unreadableState), onFailure: .abort)]

        // signIn and confirmSwitch depend on all eight durable facts.
        for fact in AccountLifecycle.Fact.allCases {
            let sameAccountState = AccountLifecycle.State(session: baseSession, sessionItemTokenID: Self.t1, unreadable: [fact])
            #expect(
                AccountLifecycle.plan(sameAccountState, .signIn(account: Self.a, tokenID: Self.t2)) == abortPlan,
                "signIn must abort when \(fact) is unreadable"
            )
            #expect(
                AccountLifecycle.plan(sameAccountState, .confirmSwitch(to: Self.b, tokenID: Self.t2)) == abortPlan,
                "confirmSwitch must abort when \(fact) is unreadable"
            )
        }

        // signOut, endLocal, and sessionEnded depend on sessionItem, check, and vault.
        for fact in [AccountLifecycle.Fact.sessionItem, .check, .vault] {
            let state = AccountLifecycle.State(session: baseSession, sessionItemTokenID: Self.t1, unreadable: [fact])
            #expect(
                AccountLifecycle.plan(state, .signOut) == abortPlan,
                "signOut must abort when \(fact) is unreadable"
            )
            #expect(
                AccountLifecycle.plan(state, .endLocal) == abortPlan,
                "endLocal must abort when \(fact) is unreadable"
            )
            #expect(
                AccountLifecycle.plan(state, .sessionEnded(tokenID: Self.t1, word: .cannotSay, sessionSaved: true)) == abortPlan,
                "sessionEnded must abort when \(fact) is unreadable"
            )
        }

        // deleteAccount and active-check accountDeleted depend on pendingDeletes.
        let deleteUnreadable = AccountLifecycle.State(session: baseSession, unreadable: [.pendingDeletes])
        #expect(AccountLifecycle.plan(deleteUnreadable, .deleteAccount(account: Self.a, askedGeneration: 0)) == abortPlan)
        let activeCheckUnreadable = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: false),
            checkTokenID: Self.t1,
            unreadable: [.pendingDeletes]
        )
        #expect(AccountLifecycle.plan(activeCheckUnreadable, .answered(tokenID: Self.t1, word: .accountDeleted)) == abortPlan)

        // startFresh depends on vault listing.
        let sfUnreadable = AccountLifecycle.State(session: baseSession, unreadable: [.vault])
        #expect(AccountLifecycle.plan(sfUnreadable, .startFresh) == abortPlan)

        // `owed` skips ONLY steps whose facts are unknown and keeps independent cleanups.
        let partialUnknown = AccountLifecycle.State(
            session: baseSession,
            sessionItemTokenID: Self.t1,
            checkTokenID: nil,
            vault: [
                Self.t3: .init(.proof, Self.b),
                Self.t4: .init(.toAsk, Self.a),
            ],
            pendingList: [],
            pendingItems: [Self.t3],
            liveTokens: [Self.t4],
            pendingDeletes: [Self.b: .init(scope: .accountOnly, localErased: true, secretsDeleted: false)],
            unreadable: [.check],
            sessionEpoch: 2
        )
        let owed = AccountLifecycle.owed(partialUnknown)
        #expect(!owed.contains { if case .releaseCheck = $0.step { true } else { false } })
        #expect(owed.contains { $0.step == .deleteEverything(account: Self.b, scope: .accountOnly) })
        #expect(owed.contains { $0.step == .listOrphan(Self.t3) })
        #expect(owed.contains { $0.step == .keepPending(Self.t4) })
        #expect(owed.contains { $0.step == .forget(except: Self.a, expectedEpoch: 2) })
        #expect(owed.contains { $0.step == .signOutOnServer(Self.t3) })
        #expect(owed.contains { $0.step == .signOutOnServer(Self.t4) })
    }

    @Test func endLocalAndSessionEndedArePlannedByAccountLifecycle() throws {
        let state = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            checkTokenID: Self.t2,
            sessionEpoch: 6,
            vaultGeneration: 9
        )
        let eraseExp = AccountLifecycle.EraseExpectation(
            account: Self.a,
            sessionItemTokenID: Self.t1,
            sessionFileTokenID: Self.t1,
            sessionEpoch: 6
        )
        #expect(AccountLifecycle.plan(state, .endLocal) == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.ensureHeld(Self.t2), onFailure: .abort),
            .init(.erase(deleteAccountKey: false, expected: eraseExp), onFailure: .abort),
            .init(.releaseCheck(expectedTokenID: Self.t2, expectedEpoch: 7), onFailure: .continueAndOwe),
        ])

        let endedSaved = AccountLifecycle.plan(
            state,
            .sessionEnded(tokenID: Self.t1, word: .proof(Self.a, endedMs: 123), sessionSaved: true)
        )
        #expect(endedSaved == [
            .init(.sweep(ending: false), onFailure: .continueAndOwe),
            .init(.keepCheck(Self.t1, expectedEpoch: 6), onFailure: .abort),
            .init(.recordAnswer(Self.t1, .proof(Self.a, endedMs: 123), expectedGeneration: 9), onFailure: .abort),
            .init(.deleteInvalidSession(Self.t1, expectedEpoch: 6, requireHeld: false, requireCheck: true), onFailure: .continueAndOwe),
        ])

        let endedUnsaved = AccountLifecycle.plan(
            state,
            .sessionEnded(tokenID: Self.t1, word: .cannotSay, sessionSaved: false)
        )
        #expect(endedUnsaved == [
            .init(.sweep(ending: false), onFailure: .continueAndOwe),
            .init(.keepCheck(Self.t1, expectedEpoch: 6), onFailure: .continueAndOwe),
            .init(.recordAnswer(Self.t1, .cannotSay, expectedGeneration: 9), onFailure: .abort),
        ])

        // ResetProofVault.token(withID:) looks up both `.endedSession` and `.resetProof` items.
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let checkRaw = Crypto.random32()
        let proofRaw = Crypto.random32()
        let checkID = try #require(AccountLifecycle.tokenID(of: checkRaw))
        let proofID = try #require(AccountLifecycle.tokenID(of: proofRaw))
        try store.write(.endedSession, checkRaw)
        try vault.record(proofRaw, .proof(Self.a), nowMs: 100)
        #expect(try vault.token(withID: checkID) == checkRaw)
        #expect(try vault.token(withID: proofID) == proofRaw)
        #expect(try vault.token(withID: Self.t4) == nil)
    }

    @Test func accountScopedDeleteEverythingPreservesOtherAccountsProofsAndDeviceItems() throws {
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let proofA = Crypto.random32()
        let proofB = Crypto.random32()
        let unknownToken = Crypto.random32()
        let sessionB = Crypto.random32()
        let checkB = Crypto.random32()
        let deviceKey = DeviceKey()

        try store.write(.accountKey(Self.a), AccountKey().signing.seed)
        try store.write(.localAccountKey(Self.a), AccountKey().signing.seed)
        try store.write(.accountKey(Self.b), AccountKey().signing.seed)
        try store.write(.session, sessionB)
        try store.write(.endedSession, checkB)
        try store.store(deviceKey)
        try vault.record(proofA, .proof(Self.a), nowMs: 100)
        try vault.record(proofB, .proof(Self.b), nowMs: 200)
        try vault.record(unknownToken, .unknown(ResetProofVault.unknownAccount), nowMs: 300)

        try store.deleteEverything(account: Self.a, wholeVault: false)

        // Account A's keys and vault entries are gone.
        #expect(try store.read(.accountKey(Self.a)) == nil)
        #expect(try store.read(.localAccountKey(Self.a)) == nil)
        #expect(try !vault.holds(proofA))
        // Account B's keys, proof, unknown-account entries, and device items survive untouched.
        #expect(try store.read(.accountKey(Self.b)) != nil)
        #expect(try vault.holds(proofB))
        #expect(try vault.holds(unknownToken))
        #expect(try store.read(.session) == sessionB)
        #expect(try store.read(.endedSession) == checkB)
        #expect(try store.deviceKey()?.publicKey == deviceKey.publicKey)
    }

    @Test func eraseRevalidatesExpectedSessionTokenAndEpoch() async throws {
        let harness = ModelHarness(rng: SeededRNG(state: 0x1001))
        let (_, t1) = await harness.signInNewSession(account: Self.a)
        let staleExpectation = await harness.currentEraseExpectation()
        let (_, t2) = await harness.signInNewSession(account: Self.a)
        #expect(t1 != t2)

        // Executing the stale `.erase` step throws `.sessionChanged` and leaves `t2` intact.
        await #expect(throws: AccountLifecycle.StaleError.sessionChanged) {
            try await harness.executeStepDirectly(.erase(deleteAccountKey: false, expected: staleExpectation))
        }
        #expect(await harness.currentSessionTokenID() == t2)
        #expect(await harness.durableSessionAccount() == Self.a)

        // Even with matching epoch, if Keychain `.session` now holds a different token, `.erase` aborts.
        var wrongItemExpectation = await harness.currentEraseExpectation()
        wrongItemExpectation.sessionItemTokenID = t1
        await #expect(throws: AccountLifecycle.StaleError.sessionChanged) {
            try await harness.executeStepDirectly(.erase(deleteAccountKey: false, expected: wrongItemExpectation))
        }
        #expect(await harness.currentSessionTokenID() == t2)
        #expect(await harness.durableSessionAccount() == Self.a)
    }

    @Test func startFreshReadsDirectlyWithinLimitAndAsksFirstOnOverflow() {
        let session = AccountLifecycle.State.Session(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true)
        var fitVault: [ID16: ResetProofVault.Entry] = [:]
        for i in 0..<8 {
            fitVault[ID16(Data(repeating: UInt8(10 + i), count: 16))!] = .init(.proof, Self.a)
            fitVault[ID16(Data(repeating: UInt8(30 + i), count: 16))!] = .init(.toAsk, Self.a)
        }
        let fitState = AccountLifecycle.State(session: session, sessionItemTokenID: Self.t1, vault: fitVault)
        #expect(AccountLifecycle.plan(fitState, .startFresh) == [
            .init(.readStartFreshTokens(account: Self.a), onFailure: .abort),
        ])

        var overflowVault = fitVault
        let extraUnknown = ID16(Data(repeating: 0x99, count: 16))!
        overflowVault[extraUnknown] = .init(.toAsk, ResetProofVault.unknownAccount)
        let overflowState = AccountLifecycle.State(session: session, sessionItemTokenID: Self.t1, vault: overflowVault)
        let steps = AccountLifecycle.plan(overflowState, .startFresh)
        #expect(steps.count == 2)
        if case .askStatus(let ask) = steps[0].step {
            #expect(ask.count == 9)
            #expect(ask.contains(extraUnknown))
            #expect(steps[0].policy == .continueAndOwe)
        } else {
            Issue.record("expected .askStatus before .readStartFreshTokens on overflow, got \(steps)")
        }
        #expect(steps[1] == .init(.readStartFreshTokens(account: Self.a), onFailure: .abort))
    }

    @Test func answeredLiveTokenGetsListedNeverSignedOutDirectly() {
        let session = AccountLifecycle.State.Session(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true)
        let unlisted = AccountLifecycle.State(
            session: session,
            sessionItemTokenID: Self.t1,
            vault: [Self.t2: .init(.toAsk, Self.a)]
        )
        let unlistedSteps = AccountLifecycle.plan(unlisted, .answered(tokenID: Self.t2, word: .live))
        #expect(unlistedSteps == [.init(.keepPending(Self.t2), onFailure: .continueAndOwe)])

        let orphan = AccountLifecycle.State(
            session: session,
            sessionItemTokenID: Self.t1,
            vault: [Self.t2: .init(.toAsk, Self.a)],
            pendingItems: [Self.t2]
        )
        let orphanSteps = AccountLifecycle.plan(orphan, .answered(tokenID: Self.t2, word: .live))
        #expect(orphanSteps == [.init(.listOrphan(Self.t2), onFailure: .continueAndOwe)])

        let ownInVault = AccountLifecycle.State(
            session: session,
            sessionItemTokenID: Self.t1,
            vault: [Self.t1: .init(.toAsk, Self.a)]
        )
        #expect(AccountLifecycle.plan(ownInVault, .answered(tokenID: Self.t1, word: .live)).isEmpty)

        let alreadyListed = AccountLifecycle.State(
            session: session,
            sessionItemTokenID: Self.t1,
            vault: [Self.t2: .init(.toAsk, Self.a)],
            pendingList: [Self.t2],
            pendingItems: [Self.t2]
        )
        #expect(AccountLifecycle.plan(alreadyListed, .answered(tokenID: Self.t2, word: .live)).isEmpty)
    }

    @Test func answeredCheckVerdictsHandleAccountDeletedExpiredAndProof() {
        let invalidSession = AccountLifecycle.State.Session(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: false)
        let state = AccountLifecycle.State(
            session: invalidSession,
            checkTokenID: Self.t1,
            vault: [Self.t1: .init(.toAsk, Self.a)],
            sessionEpoch: 4,
            vaultGeneration: 8
        )
        let expectedErase = AccountLifecycle.EraseExpectation(
            account: Self.a,
            sessionItemTokenID: nil,
            sessionFileTokenID: Self.t1,
            sessionEpoch: 4
        )
        #expect(AccountLifecycle.plan(state, .answered(tokenID: Self.t1, word: .accountDeleted)) == [
            .init(.recordPendingDelete(account: Self.a, scope: .wholeVault, localErased: false, expectedEpoch: 4), onFailure: .abort),
            .init(.erase(deleteAccountKey: true, expected: expectedErase, pendingDeleteAccounts: [Self.a]), onFailure: .continueAndOwe),
            .init(.deleteEverything(account: Self.a, scope: .wholeVault), onFailure: .continueAndOwe),
        ])
        #expect(AccountLifecycle.plan(state, .answered(tokenID: Self.t1, word: .expired)) == [
            .init(.recordAnswer(Self.t1, .no, expectedGeneration: 8), onFailure: .abort),
            .init(.dropCheck(expectedTokenID: Self.t1, expectedEpoch: 4), onFailure: .continueAndOwe),
        ])
        #expect(AccountLifecycle.plan(state, .answered(tokenID: Self.t1, word: .ended(.proof(Self.a, endedMs: 99)))) == [
            .init(.recordAnswer(Self.t1, .proof(Self.a, endedMs: 99), expectedGeneration: 8), onFailure: .continueAndOwe),
        ])
        #expect(AccountLifecycle.plan(state, .answered(tokenID: Self.t4, word: .ended(.proof(Self.a, endedMs: 99)))).isEmpty)
    }

    @Test func answeredAccountDeletedRequiresMatchingSessionTokenIDOrLegacyFile() {
        // Stale check credential from another account's old session (`session.tokenID != checkTokenID`):
        // never triggers destructive cleanup; records `.no` and drops the stale check.
        let staleState = AccountLifecycle.State(
            session: .init(account: Self.b, tokenID: Self.t2, invalid: true, fileNamesSessionItem: false),
            checkTokenID: Self.t1,
            vault: [
                Self.t1: .init(.toAsk, ResetProofVault.unknownAccount),
                Self.t2: .init(.proof, Self.b),
            ],
            sessionEpoch: 4,
            vaultGeneration: 8
        )
        #expect(AccountLifecycle.plan(staleState, .answered(tokenID: Self.t1, word: .accountDeleted)) == [
            .init(.recordAnswer(Self.t1, .no, expectedGeneration: 8), onFailure: .abort),
            .init(.dropCheck(expectedTokenID: Self.t1, expectedEpoch: 4), onFailure: .continueAndOwe),
        ])

        // Matching token id triggers whole-vault deletion for the current invalid session's account.
        let matchingState = AccountLifecycle.State(
            session: .init(account: Self.b, tokenID: Self.t2, invalid: true, fileNamesSessionItem: false),
            checkTokenID: Self.t2,
            sessionEpoch: 4,
            vaultGeneration: 8
        )
        let matchingErase = AccountLifecycle.EraseExpectation(
            account: Self.b,
            sessionItemTokenID: nil,
            sessionFileTokenID: Self.t2,
            sessionEpoch: 4
        )
        #expect(AccountLifecycle.plan(matchingState, .answered(tokenID: Self.t2, word: .accountDeleted)) == [
            .init(.recordPendingDelete(account: Self.b, scope: .wholeVault, localErased: false, expectedEpoch: 4), onFailure: .abort),
            .init(.erase(deleteAccountKey: true, expected: matchingErase, pendingDeleteAccounts: [Self.b]), onFailure: .continueAndOwe),
            .init(.deleteEverything(account: Self.b, scope: .wholeVault), onFailure: .continueAndOwe),
        ])

        // Legacy session file without a recorded token id keeps today's destructive behaviour.
        let legacyState = AccountLifecycle.State(
            session: .init(account: Self.b, tokenID: nil, invalid: true, fileNamesSessionItem: false),
            checkTokenID: Self.t1,
            sessionEpoch: 4,
            vaultGeneration: 8
        )
        let legacyErase = AccountLifecycle.EraseExpectation(
            account: Self.b,
            sessionItemTokenID: nil,
            sessionFileTokenID: nil,
            sessionEpoch: 4
        )
        #expect(AccountLifecycle.plan(legacyState, .answered(tokenID: Self.t1, word: .accountDeleted)) == [
            .init(.recordPendingDelete(account: Self.b, scope: .wholeVault, localErased: false, expectedEpoch: 4), onFailure: .abort),
            .init(.erase(deleteAccountKey: true, expected: legacyErase, pendingDeleteAccounts: [Self.b]), onFailure: .continueAndOwe),
            .init(.deleteEverything(account: Self.b, scope: .wholeVault), onFailure: .continueAndOwe),
        ])
    }

    @Test func anEndedReplyForTheActiveCheckWithRemovedPlansTheJoinedKeyRevocation() {
        let removedWord = AccountLifecycle.resolveStatusWord(
            from: .sessionInvalid(accountDeleted: false, bareNo: false, word: .no, reason: .removed),
            isActiveCheck: true
        )
        #expect(removedWord == .ended(.no, reason: .removed))

        let replacedWord = AccountLifecycle.resolveStatusWord(
            from: .sessionInvalid(accountDeleted: false, bareNo: false, word: .proof(Self.a, endedMs: 55), reason: .replaced),
            isActiveCheck: true
        )
        #expect(replacedWord == .ended(.proof(Self.a, endedMs: 55), reason: .replaced))

        let state = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: false),
            checkTokenID: Self.t1,
            vault: [Self.t1: .init(.toAsk, Self.a)],
            sessionEpoch: 4,
            vaultGeneration: 8
        )
        let removedSteps = AccountLifecycle.plan(state, .answered(tokenID: Self.t1, word: removedWord))
        #expect(removedSteps == [
            .init(.revokeJoinedKey(account: Self.a, expectedTokenID: Self.t1), onFailure: .continueAndOwe),
            .init(.recordAnswer(Self.t1, .no, expectedGeneration: 8), onFailure: .continueAndOwe),
        ])
        let revokeIdx = removedSteps.firstIndex { $0.step == .revokeJoinedKey(account: Self.a, expectedTokenID: Self.t1) }
        let recordIdx = removedSteps.firstIndex { $0.step == .recordAnswer(Self.t1, .no, expectedGeneration: 8) }
        #expect(revokeIdx != nil && recordIdx != nil)
        if let revokeIdx, let recordIdx {
            #expect(revokeIdx < recordIdx)
        }

        let replacedSteps = AccountLifecycle.plan(state, .answered(tokenID: Self.t1, word: replacedWord))
        #expect(replacedSteps == [
            .init(.revokeJoinedKey(account: Self.a, expectedTokenID: Self.t1), onFailure: .continueAndOwe),
            .init(.recordAnswer(Self.t1, .proof(Self.a, endedMs: 55), expectedGeneration: 8), onFailure: .continueAndOwe),
        ])

        // Without a removal/replacement reason, no revocation step is added.
        #expect(AccountLifecycle.plan(state, .answered(tokenID: Self.t1, word: .ended(.cannotSay, reason: nil))) == [
            .init(.recordAnswer(Self.t1, .cannotSay, expectedGeneration: 8), onFailure: .continueAndOwe),
        ])
    }

    @Test func anEndedReplyForAVaultTokenWithoutAKnownAccountPlansNoRevocation() {
        let word = AccountLifecycle.resolveStatusWord(
            from: .sessionInvalid(accountDeleted: false, bareNo: false, word: .no, reason: .removed),
            isActiveCheck: false
        )
        #expect(word == .ended(.no, reason: .removed))

        let state = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: false),
            checkTokenID: Self.t1,
            vault: [Self.t2: .init(.toAsk, ResetProofVault.unknownAccount)],
            sessionEpoch: 4,
            vaultGeneration: 8
        )
        let steps = AccountLifecycle.plan(state, .answered(tokenID: Self.t2, word: word))
        #expect(steps == [
            .init(.recordAnswer(Self.t2, .no, expectedGeneration: 8), onFailure: .continueAndOwe),
        ])
        #expect(!steps.contains { if case .revokeJoinedKey = $0.step { true } else { false } })

        // Even when signed out, a vault token with no known account never plans `.revokeJoinedKey`.
        let signedOutState = AccountLifecycle.State(
            session: nil,
            vault: [Self.t2: .init(.toAsk, ResetProofVault.unknownAccount)],
            vaultGeneration: 3
        )
        let replacedSteps = AccountLifecycle.plan(
            signedOutState,
            .answered(tokenID: Self.t2, word: .ended(.proof(Self.a, endedMs: 77), reason: .replaced))
        )
        #expect(replacedSteps == [
            .init(.recordAnswer(Self.t2, .proof(Self.a, endedMs: 77), expectedGeneration: 3), onFailure: .continueAndOwe),
        ])
    }

    @Test func anEndedReplyWhoseTokenIsNotTheSessionsPlansNoRevocation() {
        // Active check token differs from `session.tokenID`.
        let mismatched = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t2, invalid: true, fileNamesSessionItem: false),
            checkTokenID: Self.t1,
            vault: [Self.t1: .init(.toAsk, Self.a)],
            sessionEpoch: 4,
            vaultGeneration: 8
        )
        let mismatchedSteps = AccountLifecycle.plan(
            mismatched,
            .answered(tokenID: Self.t1, word: .ended(.no, reason: .removed))
        )
        #expect(mismatchedSteps == [
            .init(.recordAnswer(Self.t1, .no, expectedGeneration: 8), onFailure: .continueAndOwe),
        ])

        // Legacy session file with `tokenID == nil` cannot prove the check belongs to this session.
        let legacy = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: nil, invalid: true, fileNamesSessionItem: false),
            checkTokenID: Self.t1,
            vault: [Self.t1: .init(.toAsk, Self.a)],
            sessionEpoch: 4,
            vaultGeneration: 8
        )
        let legacySteps = AccountLifecycle.plan(
            legacy,
            .answered(tokenID: Self.t1, word: .ended(.proof(Self.a, endedMs: 12), reason: .replaced))
        )
        #expect(legacySteps == [
            .init(.recordAnswer(Self.t1, .proof(Self.a, endedMs: 12), expectedGeneration: 8), onFailure: .continueAndOwe),
        ])

        // Non-check vault token belonging to the same account, or a live session (`invalid: false`).
        let liveSession = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            checkTokenID: Self.t1,
            vault: [Self.t1: .init(.toAsk, Self.a)],
            sessionEpoch: 4,
            vaultGeneration: 8
        )
        let liveSteps = AccountLifecycle.plan(
            liveSession,
            .answered(tokenID: Self.t1, word: .ended(.no, reason: .removed))
        )
        #expect(liveSteps == [
            .init(.recordAnswer(Self.t1, .no, expectedGeneration: 8), onFailure: .continueAndOwe),
        ])
    }

    @Test func deleteAccountForAnotherGenerationPlansAccountOnlyWithoutErase() {
        // B signed in at epoch 6 while A's Delete Account was asked at epoch 5 (F1).
        let state = AccountLifecycle.State(
            session: .init(account: Self.b, tokenID: Self.t2, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t2,
            localFiles: .init(sessionFilePresent: true, sessionFileAccount: Self.b, storeFilesPresent: true),
            sessionEpoch: 6
        )
        let steps = AccountLifecycle.plan(state, .deleteAccount(account: Self.a, askedGeneration: 5))
        #expect(steps == [
            .init(.recordPendingDelete(account: Self.a, scope: .accountOnly, localErased: true, expectedEpoch: nil), onFailure: .abort),
            .init(.deleteEverything(account: Self.a, scope: .accountOnly), onFailure: .continueAndOwe),
        ])
        #expect(!steps.contains { if case .erase = $0.step { true } else { false } })
    }

    @Test func owedRebuildsMatchingCheckBeforeDeletingInvalidSession() {
        // Older check `t2` present; invalid session's `.session` item is `t1` (F4).
        let state = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            checkTokenID: Self.t2,
            vault: [
                Self.t1: .init(.toAsk, Self.a),
                Self.t2: .init(.toAsk, Self.b),
            ],
            sessionEpoch: 4
        )
        let steps = AccountLifecycle.owed(state)
        let keepIdx = steps.firstIndex { $0.step == .keepCheck(Self.t1, expectedEpoch: 4) }
        let delIdx = steps.firstIndex { $0.step == .deleteInvalidSession(Self.t1, expectedEpoch: 4, requireHeld: true, requireCheck: true) }
        #expect(keepIdx != nil && delIdx != nil)
        if let keepIdx, let delIdx {
            #expect(keepIdx < delIdx)
        }

        // Unreadable check or vault skips `.deleteInvalidSession`.
        for fact in [AccountLifecycle.Fact.check, .vault] {
            var blocked = state
            blocked.unreadable = [fact]
            #expect(!AccountLifecycle.owed(blocked).contains {
                if case .deleteInvalidSession = $0.step { true } else { false }
            })
        }
    }

    @Test func pendingDeleteCompletionBitsAndAbsenceRecomputation() {
        // Database survived deletion after session.json and secrets were removed (F5, r31).
        let leftoverDB = AccountLifecycle.State(
            session: nil,
            pendingDeletes: [Self.a: .init(scope: .wholeVault, localErased: false, secretsDeleted: true)],
            localFiles: .init(sessionFilePresent: false, sessionFileAccount: nil, storeFilesPresent: true),
            sessionEpoch: 2
        )
        #expect(AccountLifecycle.hasPendingFolderErase(in: leftoverDB))
        let owed = AccountLifecycle.owed(leftoverDB)
        #expect(owed == [
            .init(
                .erase(
                    deleteAccountKey: true,
                    expected: .init(account: nil, sessionItemTokenID: nil, sessionFileTokenID: nil, sessionEpoch: 2),
                    pendingDeleteAccounts: [Self.a]
                ),
                onFailure: .continueAndOwe
            ),
        ])
        // Adoption of B must erase the folder with `.abort` before `.writeSession`.
        let adoptB = AccountLifecycle.plan(leftoverDB, .signIn(account: Self.b, tokenID: Self.t2))
        let eraseIdx = adoptB.firstIndex {
            $0 == .init(
                .erase(
                    deleteAccountKey: true,
                    expected: .init(account: nil, sessionItemTokenID: nil, sessionFileTokenID: nil, sessionEpoch: 2),
                    pendingDeleteAccounts: [Self.a]
                ),
                onFailure: .abort
            )
        }
        let writeIdx = adoptB.firstIndex { $0.step == .writeSession(account: Self.b, tokenID: Self.t2, expectedEpoch: 3) }
        #expect(eraseIdx != nil && writeIdx != nil)
        if let eraseIdx, let writeIdx { #expect(eraseIdx < writeIdx) }

        // Crash between file removal and setting `localErased = true` (r30): `owed` plans `.confirmLocalErased`.
        let absentOnDisk = AccountLifecycle.State(
            session: nil,
            pendingDeletes: [Self.a: .init(scope: .wholeVault, localErased: false, secretsDeleted: true)],
            localFiles: .init(sessionFilePresent: false, sessionFileAccount: nil, storeFilesPresent: false),
            sessionEpoch: 2
        )
        #expect(!AccountLifecycle.hasPendingFolderErase(in: absentOnDisk))
        #expect(AccountLifecycle.owed(absentOnDisk) == [
            .init(.confirmLocalErased(account: Self.a), onFailure: .continueAndOwe),
        ])

        // F1 account-only debt with `localErased = true` while B is signed in never erases B's files.
        let accountOnlyDebt = AccountLifecycle.State(
            session: .init(account: Self.b, tokenID: Self.t2, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t2,
            pendingDeletes: [Self.a: .init(scope: .accountOnly, localErased: true, secretsDeleted: false)],
            localFiles: .init(sessionFilePresent: true, sessionFileAccount: Self.b, storeFilesPresent: true),
            sessionEpoch: 3
        )
        #expect(!AccountLifecycle.hasPendingFolderErase(in: accountOnlyDebt))
        #expect(AccountLifecycle.owed(accountOnlyDebt) == [
            .init(.deleteEverything(account: Self.a, scope: .accountOnly), onFailure: .continueAndOwe),
        ])
    }

    @Test(.timeLimit(.minutes(2)))
    func staleDeleteAccountPreservesIncompleteLocalErase() {
        // C1 (F1/F5): a stale Delete Account answer for A when A already has an incomplete local
        // erase (`localErased: false`) and leftover store files must never plan `localErased: true`.
        let leftoverDB = AccountLifecycle.State(
            session: nil,
            pendingDeletes: [Self.a: .init(scope: .wholeVault, localErased: false, secretsDeleted: true)],
            localFiles: .init(sessionFilePresent: false, sessionFileAccount: nil, storeFilesPresent: true),
            sessionEpoch: 2
        )
        #expect(AccountLifecycle.plan(leftoverDB, .deleteAccount(account: Self.a, askedGeneration: 1)) == [
            .init(.recordPendingDelete(account: Self.a, scope: .accountOnly, localErased: false, expectedEpoch: nil), onFailure: .abort),
            .init(.deleteEverything(account: Self.a, scope: .accountOnly), onFailure: .continueAndOwe),
        ])

        // Even with no existing record yet, leftover files without another account owning the
        // folder keep `localErased: false`.
        let unrecordedLeftover = AccountLifecycle.State(
            session: nil,
            localFiles: .init(sessionFilePresent: false, sessionFileAccount: nil, storeFilesPresent: true),
            sessionEpoch: 2
        )
        #expect(AccountLifecycle.plan(unrecordedLeftover, .deleteAccount(account: Self.a, askedGeneration: 1)) == [
            .init(.recordPendingDelete(account: Self.a, scope: .accountOnly, localErased: false, expectedEpoch: nil), onFailure: .abort),
            .init(.deleteEverything(account: Self.a, scope: .accountOnly), onFailure: .continueAndOwe),
        ])

        // An existing `localErased: false` record is preserved even if another account is present;
        // only `.confirmLocalErased` / `.erase` completes it.
        let existingIncomplete = AccountLifecycle.State(
            session: .init(account: Self.b, tokenID: Self.t2, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t2,
            pendingDeletes: [Self.a: .init(scope: .wholeVault, localErased: false, secretsDeleted: true)],
            localFiles: .init(sessionFilePresent: true, sessionFileAccount: Self.b, storeFilesPresent: true),
            sessionEpoch: 3
        )
        #expect(AccountLifecycle.plan(existingIncomplete, .deleteAccount(account: Self.a, askedGeneration: 1)) == [
            .init(.recordPendingDelete(account: Self.a, scope: .accountOnly, localErased: false, expectedEpoch: nil), onFailure: .abort),
            .init(.deleteEverything(account: Self.a, scope: .accountOnly), onFailure: .continueAndOwe),
        ])

        // C5 (F1): with no prior incomplete record, a stale Delete Account answer whose account
        // equals a newer same-account successor's records `localErased: true` so the successor's
        // folder is never erased on a later `.start` or adoption.
        let sameAccountSuccessor = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t2, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t2,
            localFiles: .init(sessionFilePresent: true, sessionFileAccount: Self.a, storeFilesPresent: true),
            sessionEpoch: 2
        )
        #expect(AccountLifecycle.plan(sameAccountSuccessor, .deleteAccount(account: Self.a, askedGeneration: 1)) == [
            .init(.recordPendingDelete(account: Self.a, scope: .accountOnly, localErased: true, expectedEpoch: nil), onFailure: .abort),
            .init(.deleteEverything(account: Self.a, scope: .accountOnly), onFailure: .continueAndOwe),
        ])
        var withSameAccountDebt = sameAccountSuccessor
        withSameAccountDebt.pendingDeletes = [Self.a: .init(scope: .accountOnly, localErased: true, secretsDeleted: false)]
        #expect(AccountLifecycle.isLocallyErased(
            for: Self.a,
            record: .init(scope: .accountOnly, localErased: true, secretsDeleted: false),
            in: withSameAccountDebt
        ))
        #expect(!AccountLifecycle.hasPendingFolderErase(in: withSameAccountDebt))
        #expect(AccountLifecycle.owed(withSameAccountDebt) == [
            .init(.deleteEverything(account: Self.a, scope: .accountOnly), onFailure: .continueAndOwe),
        ])
        // A different account signing in over a live same-account successor with account-only debt
        // still requires switch confirmation.
        #expect(AccountLifecycle.plan(withSameAccountDebt, .signIn(account: Self.b, tokenID: Self.t3)).isEmpty)

        // An existing incomplete record (`localErased: false`) keeps its false bit even for the same account (C1).
        var sameAccountIncomplete = sameAccountSuccessor
        sameAccountIncomplete.pendingDeletes = [Self.a: .init(scope: .wholeVault, localErased: false, secretsDeleted: true)]
        #expect(AccountLifecycle.plan(sameAccountIncomplete, .deleteAccount(account: Self.a, askedGeneration: 1)) == [
            .init(.recordPendingDelete(account: Self.a, scope: .accountOnly, localErased: false, expectedEpoch: nil), onFailure: .abort),
            .init(.deleteEverything(account: Self.a, scope: .accountOnly), onFailure: .continueAndOwe),
        ])

        // A3 (F1): an unreadable `pending-folder-erase` marker during a stale Delete Account answer
        // never manufactures fresh `localErased = false` debt against a same-account (or
        // different-account) successor when no prior incomplete record exists, while preserving an
        // existing incomplete record's false bit.
        var sameAccountUnreadableMarker = sameAccountSuccessor
        sameAccountUnreadableMarker.unreadable = [.pendingFolderErase]
        #expect(AccountLifecycle.plan(sameAccountUnreadableMarker, .deleteAccount(account: Self.a, askedGeneration: 1)) == [
            .init(.recordPendingDelete(account: Self.a, scope: .accountOnly, localErased: true, expectedEpoch: nil), onFailure: .abort),
            .init(.deleteEverything(account: Self.a, scope: .accountOnly), onFailure: .continueAndOwe),
        ])
        var sameAccountIncompleteUnreadableMarker = sameAccountIncomplete
        sameAccountIncompleteUnreadableMarker.unreadable = [.pendingFolderErase]
        #expect(AccountLifecycle.plan(sameAccountIncompleteUnreadableMarker, .deleteAccount(account: Self.a, askedGeneration: 1)) == [
            .init(.recordPendingDelete(account: Self.a, scope: .accountOnly, localErased: false, expectedEpoch: nil), onFailure: .abort),
            .init(.deleteEverything(account: Self.a, scope: .accountOnly), onFailure: .continueAndOwe),
        ])
        let otherAccountUnreadableMarker = AccountLifecycle.State(
            session: .init(account: Self.b, tokenID: Self.t2, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t2,
            localFiles: .init(sessionFilePresent: true, sessionFileAccount: Self.b, storeFilesPresent: true),
            unreadable: [.pendingFolderErase],
            sessionEpoch: 3
        )
        #expect(AccountLifecycle.plan(otherAccountUnreadableMarker, .deleteAccount(account: Self.a, askedGeneration: 1)) == [
            .init(.recordPendingDelete(account: Self.a, scope: .accountOnly, localErased: true, expectedEpoch: nil), onFailure: .abort),
            .init(.deleteEverything(account: Self.a, scope: .accountOnly), onFailure: .continueAndOwe),
        ])
    }

    @Test(.timeLimit(.minutes(2)))
    func profilePhotoPresenceCountsTowardVerifiedLocalErasure() {
        // A5: a surviving `profile-photo.jpg` alone keeps `anyPresent == true`, `isLocallyErased == false`,
        // and `hasPendingFolderErase == true` for a pending deletion.
        let leftoverPhoto = AccountLifecycle.LocalFiles(
            sessionFilePresent: false,
            sessionFileAccount: nil,
            storeFilesPresent: false,
            profilePhotoPresent: true
        )
        #expect(leftoverPhoto.anyPresent)
        let state = AccountLifecycle.State(
            session: nil,
            pendingDeletes: [Self.a: .init(scope: .wholeVault, localErased: false, secretsDeleted: true)],
            localFiles: leftoverPhoto,
            sessionEpoch: 2
        )
        #expect(!AccountLifecycle.isLocallyErased(
            for: Self.a,
            record: .init(scope: .wholeVault, localErased: false, secretsDeleted: true),
            in: state
        ))
        #expect(AccountLifecycle.hasPendingFolderErase(in: state))
        #expect(AccountLifecycle.owed(state) == [
            .init(
                .erase(
                    deleteAccountKey: true,
                    expected: .init(account: nil, sessionItemTokenID: nil, sessionFileTokenID: nil, sessionEpoch: 2),
                    pendingDeleteAccounts: [Self.a]
                ),
                onFailure: .continueAndOwe
            ),
        ])
    }

    @Test(.timeLimit(.minutes(2)))
    func pendingFolderEraseBlocksOpenAndPlansEraseBeforeAdoptionAndOnStart() {
        // C6 / A5: an incomplete non-delete folder erase blocks store open, retries on `.start`,
        // and forces `.erase(..., onFailure: .abort)` before `.writeSession` on adoption.
        let leftoverSwitch = AccountLifecycle.State(
            session: nil,
            pendingFolderErase: true,
            localFiles: .init(sessionFilePresent: false, sessionFileAccount: nil, storeFilesPresent: true),
            sessionEpoch: 3
        )
        #expect(AccountLifecycle.hasPendingFolderErase(in: leftoverSwitch))
        #expect(AccountLifecycle.owed(leftoverSwitch) == [
            .init(
                .erase(
                    deleteAccountKey: false,
                    expected: .init(account: nil, sessionItemTokenID: nil, sessionFileTokenID: nil, sessionEpoch: 3)
                ),
                onFailure: .continueAndOwe
            ),
        ])
        let adoptB = AccountLifecycle.plan(leftoverSwitch, .signIn(account: Self.b, tokenID: Self.t2))
        let eraseIdx = adoptB.firstIndex {
            $0 == .init(
                .erase(
                    deleteAccountKey: false,
                    expected: .init(account: nil, sessionItemTokenID: nil, sessionFileTokenID: nil, sessionEpoch: 3)
                ),
                onFailure: .abort
            )
        }
        let writeIdx = adoptB.firstIndex { $0.step == .writeSession(account: Self.b, tokenID: Self.t2, expectedEpoch: 4) }
        #expect(eraseIdx != nil && writeIdx != nil)
        if let eraseIdx, let writeIdx { #expect(eraseIdx < writeIdx) }

        // If A's stale `session.json` also survived beside `pendingFolderErase`, signing in as B
        // proceeds directly to adoption with `.erase(..., onFailure: .abort)` rather than prompting
        // for switch confirmation again.
        let staleSessionAndFolder = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: false),
            pendingFolderErase: true,
            localFiles: .init(sessionFilePresent: true, sessionFileAccount: Self.a, storeFilesPresent: true),
            sessionEpoch: 3
        )
        let adoptOverStale = AccountLifecycle.plan(staleSessionAndFolder, .signIn(account: Self.b, tokenID: Self.t2))
        #expect(adoptOverStale.contains {
            $0 == .init(
                .erase(
                    deleteAccountKey: false,
                    expected: .init(account: Self.a, sessionItemTokenID: nil, sessionFileTokenID: Self.t1, sessionEpoch: 3)
                ),
                onFailure: .abort
            )
        })
        #expect(adoptOverStale.contains { $0.step == .writeSession(account: Self.b, tokenID: Self.t2, expectedEpoch: 4) })

        // Unreadable `.pendingFolderErase` blocks store open and fails adoption with `.unreadableState`.
        let unreadableMarker = AccountLifecycle.State(
            session: nil,
            unreadable: [.pendingFolderErase],
            sessionEpoch: 3
        )
        #expect(AccountLifecycle.hasPendingFolderErase(in: unreadableMarker))
        #expect(
            AccountLifecycle.plan(unreadableMarker, .signIn(account: Self.b, tokenID: Self.t2))
                == [.init(.fail(.unreadableState), onFailure: .abort)]
        )
        #expect(
            AccountLifecycle.plan(unreadableMarker, .confirmSwitch(to: Self.b, tokenID: Self.t2))
                == [.init(.fail(.unreadableState), onFailure: .abort)]
        )

        // C4 / A4: ownerless Messages files (`profile-photo.jpg`, store, or attachments with no
        // session file and no `pending-folder-erase` marker) are treated as an owed folder erase
        // that blocks store open, retries on `.start`, and runs `.erase(..., onFailure: .abort)`
        // before `.writeSession` on adoption.
        for ownerlessFiles in [
            AccountLifecycle.LocalFiles(profilePhotoPresent: true),
            AccountLifecycle.LocalFiles(storeFilesPresent: true),
        ] {
            let ownerless = AccountLifecycle.State(
                session: nil,
                pendingFolderErase: false,
                localFiles: ownerlessFiles,
                sessionEpoch: 2
            )
            #expect(AccountLifecycle.hasOwnerlessLocalFiles(in: ownerless))
            #expect(AccountLifecycle.hasPendingFolderErase(in: ownerless))
            #expect(AccountLifecycle.owed(ownerless) == [
                .init(
                    .erase(
                        deleteAccountKey: false,
                        expected: .init(account: nil, sessionItemTokenID: nil, sessionFileTokenID: nil, sessionEpoch: 2)
                    ),
                    onFailure: .continueAndOwe
                ),
            ])
            let adoptOwnerless = AccountLifecycle.plan(ownerless, .signIn(account: Self.b, tokenID: Self.t2))
            let ownerlessEraseIdx = adoptOwnerless.firstIndex {
                $0 == .init(
                    .erase(
                        deleteAccountKey: false,
                        expected: .init(account: nil, sessionItemTokenID: nil, sessionFileTokenID: nil, sessionEpoch: 2)
                    ),
                    onFailure: .abort
                )
            }
            let ownerlessWriteIdx = adoptOwnerless.firstIndex {
                $0.step == .writeSession(account: Self.b, tokenID: Self.t2, expectedEpoch: 3)
            }
            #expect(ownerlessEraseIdx != nil && ownerlessWriteIdx != nil)
            if let ownerlessEraseIdx, let ownerlessWriteIdx {
                #expect(ownerlessEraseIdx < ownerlessWriteIdx)
            }
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func unreadableSessionFileBlocksOpenAndAdoptionWithoutPlanningErase() {
        // R4-C1 / R4-A1: an unreadable or undecodable `session.json` (unknown ownership) must
        // NEVER be classified as ownerless local files and must NEVER plan `.erase` or delete
        // `.session` in `owed`/`.start`, while still blocking store open and session adoption.
        let unreadableSession = AccountLifecycle.State(
            session: nil,
            sessionItemTokenID: Self.t1,
            localFiles: .init(
                sessionFilePresent: true,
                sessionFileAccount: nil,
                storeFilesPresent: true,
                profilePhotoPresent: true
            ),
            unreadable: [.sessionFile],
            sessionEpoch: 2
        )
        #expect(!AccountLifecycle.hasOwnerlessLocalFiles(in: unreadableSession))
        #expect(AccountLifecycle.hasPendingFolderErase(in: unreadableSession))
        #expect(AccountLifecycle.owed(unreadableSession).isEmpty)
        #expect(AccountLifecycle.plan(unreadableSession, .start).isEmpty)
        #expect(
            AccountLifecycle.plan(unreadableSession, .signIn(account: Self.b, tokenID: Self.t2))
                == [.init(.fail(.unreadableState), onFailure: .abort)]
        )
        #expect(
            AccountLifecycle.plan(unreadableSession, .confirmSwitch(to: Self.b, tokenID: Self.t2))
                == [.init(.fail(.unreadableState), onFailure: .abort)]
        )
        #expect(
            AccountLifecycle.plan(unreadableSession, .signOut)
                == [.init(.fail(.unreadableState), onFailure: .abort)]
        )

        // Even without `.sessionFile` in `unreadable`, local files are NOT ownerless unless
        // `session.json` is positively verified absent (`sessionFilePresent == false`).
        let presentSessionFile = AccountLifecycle.State(
            session: nil,
            localFiles: .init(
                sessionFilePresent: true,
                sessionFileAccount: Self.a,
                storeFilesPresent: true,
                profilePhotoPresent: true
            ),
            sessionEpoch: 2
        )
        #expect(!AccountLifecycle.hasOwnerlessLocalFiles(in: presentSessionFile))
        #expect(!AccountLifecycle.owed(presentSessionFile).contains {
            if case .erase = $0.step { true } else { false }
        })
    }

    @Test(.timeLimit(.minutes(2)))
    func unreadableLocalFilesBlockOpenEraseAndAdoptionWithoutClearingDebt() {
        // Round 12 (A5): unreadable presence checks on store files or `profile-photo.jpg` must
        // keep erase debt (`isLocallyErased == false`, `hasPendingFolderErase == true`), must NOT
        // classify as ownerless or plan `.erase`/`.confirmLocalErased`, and must block adoption
        // and destructive transitions with `.fail(.unreadableState)`.
        for unreadableFiles in [
            AccountLifecycle.LocalFiles(storeFilesUnreadable: true),
            AccountLifecycle.LocalFiles(profilePhotoUnreadable: true),
        ] {
            let signedOut = AccountLifecycle.State(
                session: nil,
                pendingDeletes: [Self.a: .init(scope: .wholeVault, localErased: false, secretsDeleted: true)],
                pendingFolderErase: true,
                localFiles: unreadableFiles,
                sessionEpoch: 2
            )
            #expect(!AccountLifecycle.hasOwnerlessLocalFiles(in: signedOut))
            #expect(AccountLifecycle.hasPendingFolderErase(in: signedOut))
            #expect(!AccountLifecycle.isLocallyErased(
                for: Self.a,
                record: .init(scope: .wholeVault, localErased: false, secretsDeleted: true),
                in: signedOut
            ))
            #expect(AccountLifecycle.owed(signedOut).isEmpty)
            #expect(
                AccountLifecycle.plan(signedOut, .signIn(account: Self.b, tokenID: Self.t2))
                    == [.init(.fail(.unreadableState), onFailure: .abort)]
            )
            #expect(
                AccountLifecycle.plan(signedOut, .confirmSwitch(to: Self.b, tokenID: Self.t2))
                    == [.init(.fail(.unreadableState), onFailure: .abort)]
            )

            let signedIn = AccountLifecycle.State(
                session: .init(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true),
                sessionItemTokenID: Self.t1,
                localFiles: unreadableFiles,
                sessionEpoch: 2
            )
            #expect(AccountLifecycle.hasPendingFolderErase(in: signedIn))
            #expect(
                AccountLifecycle.plan(signedIn, .signOut)
                    == [.init(.fail(.unreadableState), onFailure: .abort)]
            )
            #expect(
                AccountLifecycle.plan(signedIn, .endLocal)
                    == [.init(.fail(.unreadableState), onFailure: .abort)]
            )
            #expect(
                AccountLifecycle.plan(signedIn, .deleteAccount(account: Self.a, askedGeneration: 2))
                    == [.init(.fail(.unreadableState), onFailure: .abort)]
            )
            #expect(
                AccountLifecycle.plan(signedIn, .signOutConfirmed(tokenID: Self.t1, word: nil))
                    == [.init(.fail(.unreadableState), onFailure: .abort)]
            )
        }
    }

    @Test func startWithAccountOnlyDebtAndOtherAccountsProofNeverWipesVault() {
        // B is signed in with a kept proof `t3`; A has account-only secret debt after A's vault
        // entry was already removed. `owed` plans only `.deleteEverything(A, .accountOnly)` and
        // `.start` adds only `.askStatus([t3])` so the server confirms or expires B's proof.
        let state = AccountLifecycle.State(
            session: .init(account: Self.b, tokenID: Self.t2, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t2,
            vault: [Self.t3: .init(.proof, Self.b)],
            pendingDeletes: [Self.a: .init(scope: .accountOnly, localErased: true, secretsDeleted: false)],
            localFiles: .init(sessionFilePresent: true, sessionFileAccount: Self.b, storeFilesPresent: true),
            sessionEpoch: 3
        )
        #expect(AccountLifecycle.owed(state) == [
            .init(.deleteEverything(account: Self.a, scope: .accountOnly), onFailure: .continueAndOwe),
        ])
        #expect(AccountLifecycle.plan(state, .start) == [
            .init(.deleteEverything(account: Self.a, scope: .accountOnly), onFailure: .continueAndOwe),
            .init(.askStatus([Self.t3]), onFailure: .continueAndOwe),
        ])

        // Even if A's vault entry `t1` still sits beside B's proof `t3`, neither `owed` nor `.start`
        // plans `.erase` or `.wholeVault` deletion: only account-scoped deletion of A, `.forget`
        // preserving B, and `.askStatus` for B's proof alone.
        var withBothProofs = state
        withBothProofs.vault[Self.t1] = .init(.proof, Self.a)
        #expect(AccountLifecycle.owed(withBothProofs) == [
            .init(.deleteEverything(account: Self.a, scope: .accountOnly), onFailure: .continueAndOwe),
            .init(.forget(except: Self.b, expectedEpoch: 3), onFailure: .continueAndOwe),
        ])
        #expect(AccountLifecycle.plan(withBothProofs, .start) == [
            .init(.deleteEverything(account: Self.a, scope: .accountOnly), onFailure: .continueAndOwe),
            .init(.forget(except: Self.b, expectedEpoch: 3), onFailure: .continueAndOwe),
            .init(.askStatus([Self.t3]), onFailure: .continueAndOwe),
        ])
    }

    @Test func owedPlansInterruptedSignOutEraseBeforeDeletingSessionOrSigningOut() {
        // Boot marked `invalid = true` after a failed recovery; the interrupted Sign Out obligation
        // remains visible to `owed`, which erases locally before releasing the check or signing out.
        let invalidInterrupted = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            checkTokenID: Self.t2,
            pendingList: [Self.t1],
            pendingItems: [Self.t1],
            sessionEpoch: 3
        )
        let expectedErase = AccountLifecycle.EraseExpectation(
            account: Self.a,
            sessionItemTokenID: Self.t1,
            sessionFileTokenID: Self.t1,
            sessionEpoch: 3
        )
        #expect(AccountLifecycle.owed(invalidInterrupted) == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.ensureHeld(Self.t2), onFailure: .abort),
            .init(.erase(deleteAccountKey: false, expected: expectedErase), onFailure: .abort),
            .init(.releaseCheck(expectedTokenID: Self.t2, expectedEpoch: 4), onFailure: .continueAndOwe),
            .init(.signOutOnServer(Self.t1), onFailure: .continueAndOwe),
        ])

        // Held only as an orphan `.signOutToken` item beside a live session file (list write failed):
        // `owed` still plans the local erase before listing/signing out and does not plan `.forget`.
        let orphanInterrupted = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            vault: [Self.t3: .init(.proof, Self.b)],
            pendingList: [],
            pendingItems: [Self.t1],
            sessionEpoch: 2
        )
        let orphanErase = AccountLifecycle.EraseExpectation(
            account: Self.a,
            sessionItemTokenID: Self.t1,
            sessionFileTokenID: Self.t1,
            sessionEpoch: 2
        )
        #expect(AccountLifecycle.owed(orphanInterrupted) == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.erase(deleteAccountKey: false, expected: orphanErase), onFailure: .abort),
            .init(.listOrphan(Self.t1), onFailure: .continueAndOwe),
            .init(.signOutOnServer(Self.t1), onFailure: .continueAndOwe),
        ])

        // When `.vault` or `.check` is unreadable, `owed` neither deletes `.session` nor schedules
        // `.signOutOnServer` for the interrupted Sign Out token.
        for blockedFact in [AccountLifecycle.Fact.vault, .check] {
            var blocked = invalidInterrupted
            blocked.unreadable = [blockedFact]
            let steps = AccountLifecycle.owed(blocked)
            #expect(!steps.contains { if case .deleteInvalidSession = $0.step { true } else { false } })
            #expect(!steps.contains { if case .erase = $0.step { true } else { false } })
            #expect(!steps.contains { $0.step == .signOutOnServer(Self.t1) })
        }

        // When `pendingList` is unreadable, `owed` cannot tell whether `.session` is an interrupted
        // Sign Out, so it does not delete `.session`.
        let unknownPending = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            unreadable: [.pendingList]
        )
        #expect(!AccountLifecycle.owed(unknownPending).contains {
            if case .deleteInvalidSession = $0.step { true } else { false }
        })
    }

    @Test func signOutConfirmedErasesInterruptedSignOutWithAbortBeforeDropPending() {
        let state = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            checkTokenID: Self.t2,
            pendingList: [Self.t1],
            pendingItems: [Self.t1],
            sessionEpoch: 5,
            vaultGeneration: 9
        )
        let expectedErase = AccountLifecycle.EraseExpectation(
            account: Self.a,
            sessionItemTokenID: Self.t1,
            sessionFileTokenID: Self.t1,
            sessionEpoch: 5
        )
        #expect(AccountLifecycle.plan(state, .signOutConfirmed(tokenID: Self.t1, word: .cannotSay)) == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.ensureHeld(Self.t2), onFailure: .abort),
            .init(.erase(deleteAccountKey: false, expected: expectedErase), onFailure: .abort),
            .init(.releaseCheck(expectedTokenID: Self.t2, expectedEpoch: 6), onFailure: .continueAndOwe),
            .init(.recordAnswer(Self.t1, .cannotSay, expectedGeneration: 9), onFailure: .abort),
            .init(.dropPending(Self.t1), onFailure: .continueAndOwe),
        ])

        // If any required fact is unreadable while a session file is present, abort before `.dropPending`.
        for fact in [AccountLifecycle.Fact.sessionItem, .check, .vault] {
            var unreadable = state
            unreadable.unreadable = [fact]
            #expect(
                AccountLifecycle.plan(unreadable, .signOutConfirmed(tokenID: Self.t1, word: .cannotSay))
                    == [.init(.fail(.unreadableState), onFailure: .abort)]
            )
        }

        // Confirming an unrelated pending token while another session is active does not erase it.
        #expect(AccountLifecycle.plan(state, .signOutConfirmed(tokenID: Self.t3, word: .cannotSay)) == [
            .init(.recordAnswer(Self.t3, .cannotSay, expectedGeneration: 9), onFailure: .abort),
            .init(.dropPending(Self.t3), onFailure: .continueAndOwe),
        ])
    }

    @Test func sessionAdoptionErasesInterruptedSignOutWithAbortBeforeWriteSession() {
        let invalidInterrupted = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            checkTokenID: Self.t2,
            pendingList: [Self.t1],
            pendingItems: [Self.t1],
            sessionEpoch: 3
        )
        let expectedErase = AccountLifecycle.EraseExpectation(
            account: Self.a,
            sessionItemTokenID: Self.t1,
            sessionFileTokenID: Self.t1,
            sessionEpoch: 3
        )

        // Same-account `.signIn` finishes the interrupted Sign Out's erase before `.writeSession`,
        // with every step through `.writeSession` using `.abort`.
        let signInSteps = AccountLifecycle.plan(invalidInterrupted, .signIn(account: Self.a, tokenID: Self.t4))
        #expect(signInSteps == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.ensureHeld(Self.t2), onFailure: .abort),
            .init(.erase(deleteAccountKey: false, expected: expectedErase), onFailure: .abort),
            .init(.checkJoinedKeyNotes(account: Self.a), onFailure: .abort),
            .init(.writeSession(account: Self.a, tokenID: Self.t4, expectedEpoch: 4), onFailure: .abort),
            .init(.releaseCheck(expectedTokenID: Self.t2, expectedEpoch: 5), onFailure: .continueAndOwe),
            .init(.forget(except: Self.a, expectedEpoch: 5), onFailure: .continueAndOwe),
        ])

        // Same-account `.confirmSwitch` and cross-account `.confirmSwitch` also plan one `.erase`
        // (`.abort`) before `.writeSession`.
        #expect(AccountLifecycle.plan(invalidInterrupted, .confirmSwitch(to: Self.a, tokenID: Self.t4)) == signInSteps)
        #expect(AccountLifecycle.plan(invalidInterrupted, .confirmSwitch(to: Self.b, tokenID: Self.t4)) == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.ensureHeld(Self.t2), onFailure: .abort),
            .init(.erase(deleteAccountKey: false, expected: expectedErase), onFailure: .abort),
            .init(.checkJoinedKeyNotes(account: Self.b), onFailure: .abort),
            .init(.writeSession(account: Self.b, tokenID: Self.t4, expectedEpoch: 4), onFailure: .abort),
            .init(.releaseCheck(expectedTokenID: Self.t2, expectedEpoch: 5), onFailure: .continueAndOwe),
            .init(.forget(except: Self.b, expectedEpoch: 5), onFailure: .continueAndOwe),
        ])

        // An orphan `.signOutToken` item (not yet in `pendingList`) is also recognized and erased.
        let orphanInterrupted = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            pendingList: [],
            pendingItems: [Self.t1],
            sessionEpoch: 2
        )
        let orphanErase = AccountLifecycle.EraseExpectation(
            account: Self.a,
            sessionItemTokenID: Self.t1,
            sessionFileTokenID: Self.t1,
            sessionEpoch: 2
        )
        #expect(AccountLifecycle.plan(orphanInterrupted, .signIn(account: Self.a, tokenID: Self.t4)) == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.erase(deleteAccountKey: false, expected: orphanErase), onFailure: .abort),
            .init(.checkJoinedKeyNotes(account: Self.a), onFailure: .abort),
            .init(.writeSession(account: Self.a, tokenID: Self.t4, expectedEpoch: 3), onFailure: .abort),
            .init(.forget(except: Self.a, expectedEpoch: 4), onFailure: .continueAndOwe),
        ])

        // Same incoming and existing token ID during an interrupted Sign Out still requires
        // `.ensureHeld(Self.t1)` before `.erase`, with `.abort` throughout adoption.
        let sameTokenSteps = AccountLifecycle.plan(orphanInterrupted, .signIn(account: Self.a, tokenID: Self.t1))
        #expect(sameTokenSteps == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.erase(deleteAccountKey: false, expected: orphanErase), onFailure: .abort),
            .init(.checkJoinedKeyNotes(account: Self.a), onFailure: .abort),
            .init(.writeSession(account: Self.a, tokenID: Self.t1, expectedEpoch: 3), onFailure: .abort),
            .init(.forget(except: Self.a, expectedEpoch: 4), onFailure: .continueAndOwe),
        ])
        let ensureIdx = sameTokenSteps.firstIndex { $0 == .init(.ensureHeld(Self.t1), onFailure: .abort) }
        let eraseIdx = sameTokenSteps.firstIndex { $0 == .init(.erase(deleteAccountKey: false, expected: orphanErase), onFailure: .abort) }
        let writeIdx = sameTokenSteps.firstIndex { $0 == .init(.writeSession(account: Self.a, tokenID: Self.t1, expectedEpoch: 3), onFailure: .abort) }
        #expect(ensureIdx != nil && eraseIdx != nil && writeIdx != nil)
        if let ensureIdx, let eraseIdx, let writeIdx {
            #expect(ensureIdx < eraseIdx)
            #expect(sameTokenSteps[...writeIdx].allSatisfy { $0.policy == .abort })
        }
    }

    @Test func sessionAdoptionChecksJoinedKeyNotesAfterEraseAndBeforeWriteSession() {
        let interrupted = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            pendingList: [Self.t1],
            pendingItems: [Self.t1],
            sessionEpoch: 3
        )
        let steps = AccountLifecycle.plan(interrupted, .signIn(account: Self.a, tokenID: Self.t4))
        let eraseIdx = steps.firstIndex { if case .erase = $0.step { true } else { false } }
        let checkIdx = steps.firstIndex { $0 == .init(.checkJoinedKeyNotes(account: Self.a), onFailure: .abort) }
        let writeIdx = steps.firstIndex { $0 == .init(.writeSession(account: Self.a, tokenID: Self.t4, expectedEpoch: 4), onFailure: .abort) }
        #expect(eraseIdx != nil && checkIdx != nil && writeIdx != nil)
        if let eraseIdx, let checkIdx, let writeIdx {
            #expect(eraseIdx < checkIdx)
            #expect(checkIdx + 1 == writeIdx)
        }

        // Even without an erase, adoption checks joined-key notes immediately before `.writeSession`.
        let signedOutSteps = AccountLifecycle.plan(AccountLifecycle.State(sessionEpoch: 1), .signIn(account: Self.a, tokenID: Self.t4))
        let cleanCheckIdx = signedOutSteps.firstIndex { $0 == .init(.checkJoinedKeyNotes(account: Self.a), onFailure: .abort) }
        let cleanWriteIdx = signedOutSteps.firstIndex { $0 == .init(.writeSession(account: Self.a, tokenID: Self.t4, expectedEpoch: 1), onFailure: .abort) }
        #expect(cleanCheckIdx != nil && cleanWriteIdx != nil)
        if let cleanCheckIdx, let cleanWriteIdx {
            #expect(cleanCheckIdx + 1 == cleanWriteIdx)
        }
    }

    @Test func signOutConfirmedRecordsWordWithAbortBeforeDropPending() {
        let state = AccountLifecycle.State(pendingList: [Self.t1], pendingItems: [Self.t1], vaultGeneration: 3)
        #expect(AccountLifecycle.plan(state, .signOutConfirmed(tokenID: Self.t1, word: .cannotSay)) == [
            .init(.recordAnswer(Self.t1, .cannotSay, expectedGeneration: 3), onFailure: .abort),
            .init(.dropPending(Self.t1), onFailure: .continueAndOwe),
        ])
        #expect(AccountLifecycle.plan(state, .signOutConfirmed(tokenID: Self.t1, word: .proof(Self.a, endedMs: 42))) == [
            .init(.recordAnswer(Self.t1, .proof(Self.a, endedMs: 42), expectedGeneration: 3), onFailure: .abort),
            .init(.dropPending(Self.t1), onFailure: .continueAndOwe),
        ])
        #expect(AccountLifecycle.plan(state, .signOutConfirmed(tokenID: Self.t1, word: nil)) == [
            .init(.dropPending(Self.t1), onFailure: .continueAndOwe),
        ])
    }

    @Test func owedPlansAllCleanupsIndependentlyAndRespectsRowT9() {
        let clean = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1
        )
        #expect(AccountLifecycle.owed(clean).isEmpty)

        let messy = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            checkTokenID: Self.t2,
            vault: [
                Self.t2: .init(.proof, Self.a),
                Self.t3: .init(.proof, Self.b),
                Self.t4: .init(.toAsk, Self.a),
            ],
            pendingList: [],
            pendingItems: [Self.t3],
            liveTokens: [Self.t4],
            pendingDeletes: [Self.b: .init(scope: .accountOnly, localErased: true, secretsDeleted: false)],
            sessionEpoch: 2
        )
        let owed = AccountLifecycle.owed(messy)
        #expect(owed.allSatisfy { $0.policy == .continueAndOwe })
        #expect(owed.contains { $0.step == .deleteEverything(account: Self.b, scope: .accountOnly) })
        #expect(owed.contains { $0.step == .releaseCheck(expectedTokenID: Self.t2, expectedEpoch: 2) })
        #expect(owed.contains { $0.step == .forget(except: Self.a, expectedEpoch: 2) })
        #expect(owed.contains { $0.step == .listOrphan(Self.t3) })
        #expect(owed.contains { $0.step == .keepPending(Self.t4) })
        let listOrphanIdx = owed.firstIndex { $0.step == .listOrphan(Self.t3) }!
        let keepPendingIdx = owed.firstIndex { $0.step == .keepPending(Self.t4) }!
        let signOutOrphanIdx = owed.firstIndex { $0.step == .signOutOnServer(Self.t3) }!
        let signOutLiveIdx = owed.firstIndex { $0.step == .signOutOnServer(Self.t4) }!
        #expect(listOrphanIdx < signOutOrphanIdx)
        #expect(keepPendingIdx < signOutLiveIdx)

        var rowT9 = messy
        rowT9.session?.fileNamesSessionItem = false
        #expect(!AccountLifecycle.owed(rowT9).contains { if case .forget = $0.step { true } else { false } })
    }

    @Test func retryPendingSweepsWithAbortBeforeSigningOut() {
        #expect(AccountLifecycle.plan(AccountLifecycle.State(), .retryPending).isEmpty)
        let state = AccountLifecycle.State(pendingList: [Self.t1, Self.t2], pendingItems: [Self.t1, Self.t2])
        #expect(AccountLifecycle.plan(state, .retryPending) == [
            .init(.sweep(ending: false), onFailure: .abort),
            .init(.signOutOnServer(Self.t1), onFailure: .continueAndOwe),
            .init(.signOutOnServer(Self.t2), onFailure: .continueAndOwe),
        ])
    }

    @Test func retryPendingReconcilesOrphansBeforeSigningOut() {
        // Orphan only: lists it (`.continueAndOwe`) then signs it out on the server.
        let orphanOnly = AccountLifecycle.State(
            pendingList: [],
            pendingItems: [Self.t2]
        )
        #expect(AccountLifecycle.plan(orphanOnly, .retryPending) == [
            .init(.sweep(ending: false), onFailure: .abort),
            .init(.listOrphan(Self.t2), onFailure: .continueAndOwe),
            .init(.signOutOnServer(Self.t2), onFailure: .continueAndOwe),
        ])

        // Listed ids and multiple orphans: orphans are listed first (sorted), then listed ids are
        // signed out before orphans, each id at most once.
        let mixed = AccountLifecycle.State(
            pendingList: [Self.t2, Self.t2],
            pendingItems: [Self.t2, Self.t3, Self.t1]
        )
        #expect(AccountLifecycle.plan(mixed, .retryPending) == [
            .init(.sweep(ending: false), onFailure: .abort),
            .init(.listOrphan(Self.t1), onFailure: .continueAndOwe),
            .init(.listOrphan(Self.t3), onFailure: .continueAndOwe),
            .init(.signOutOnServer(Self.t2), onFailure: .continueAndOwe),
            .init(.signOutOnServer(Self.t1), onFailure: .continueAndOwe),
            .init(.signOutOnServer(Self.t3), onFailure: .continueAndOwe),
        ])

        // Unreadable `.pendingItems` skips orphans while still retrying readable listed ids.
        let unreadableItems = AccountLifecycle.State(
            pendingList: [Self.t1],
            pendingItems: [Self.t2],
            unreadable: [.pendingItems]
        )
        #expect(AccountLifecycle.plan(unreadableItems, .retryPending) == [
            .init(.sweep(ending: false), onFailure: .abort),
            .init(.signOutOnServer(Self.t1), onFailure: .continueAndOwe),
        ])
        let unreadableItemsOnly = AccountLifecycle.State(
            pendingList: [],
            pendingItems: [Self.t2],
            unreadable: [.pendingItems]
        )
        #expect(AccountLifecycle.plan(unreadableItemsOnly, .retryPending).isEmpty)

        // Unreadable `.pendingList` skips `.listOrphan` and ignores `pendingList`, but still signs
        // out independently readable `.signOutToken` items through `.signOutOnServer`.
        let unreadableList = AccountLifecycle.State(
            pendingList: [Self.t1],
            pendingItems: [Self.t2],
            unreadable: [.pendingList]
        )
        #expect(AccountLifecycle.plan(unreadableList, .retryPending) == [
            .init(.sweep(ending: false), onFailure: .abort),
            .init(.signOutOnServer(Self.t2), onFailure: .continueAndOwe),
        ])

        // When both `.pendingList` and `.pendingItems` are unreadable (or no items exist), nothing runs.
        let unreadableBoth = AccountLifecycle.State(
            pendingList: [Self.t1],
            pendingItems: [Self.t2],
            unreadable: [.pendingList, .pendingItems]
        )
        #expect(AccountLifecycle.plan(unreadableBoth, .retryPending).isEmpty)
        let unreadableListNoItems = AccountLifecycle.State(
            pendingList: [Self.t1],
            pendingItems: [],
            unreadable: [.pendingList]
        )
        #expect(AccountLifecycle.plan(unreadableListNoItems, .retryPending).isEmpty)
    }

    @Test func unreadablePendingListSignsOutItemsAndUnblocksAdoption() {
        // `owed` and `.start` sign out readable `.signOutToken` items without `.listOrphan` and
        // without asking status for those items.
        let itemOnly = AccountLifecycle.State(
            vault: [Self.t2: .init(.toAsk, Self.a)],
            pendingList: [],
            pendingItems: [Self.t2],
            unreadable: [.pendingList]
        )
        #expect(AccountLifecycle.owed(itemOnly) == [
            .init(.signOutOnServer(Self.t2), onFailure: .continueAndOwe),
        ])
        let startSteps = AccountLifecycle.plan(itemOnly, .start)
        #expect(startSteps == [
            .init(.signOutOnServer(Self.t2), onFailure: .continueAndOwe),
        ])

        // Interrupted Sign Out recognized from `pendingItems` still erases locally before signing
        // out when `.pendingList` is unreadable, and still blocks sign-out if `.vault` is unreadable.
        let interrupted = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            pendingList: [],
            pendingItems: [Self.t1],
            unreadable: [.pendingList],
            sessionEpoch: 2
        )
        let expectedErase = AccountLifecycle.EraseExpectation(
            account: Self.a,
            sessionItemTokenID: Self.t1,
            sessionFileTokenID: Self.t1,
            sessionEpoch: 2
        )
        #expect(AccountLifecycle.owed(interrupted) == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.erase(deleteAccountKey: false, expected: expectedErase), onFailure: .abort),
            .init(.signOutOnServer(Self.t1), onFailure: .continueAndOwe),
        ])
        var interruptedBlocked = interrupted
        interruptedBlocked.unreadable.insert(.vault)
        let blockedOwed = AccountLifecycle.owed(interruptedBlocked)
        #expect(!blockedOwed.contains { if case .erase = $0.step { true } else { false } })
        #expect(!blockedOwed.contains { if case .deleteInvalidSession = $0.step { true } else { false } })
        #expect(!blockedOwed.contains { $0.step == .signOutOnServer(Self.t1) })

        // `.answered(.live)` with an unreadable list still persists an unkept live token to
        // `.signOutToken` via `.keepPending`, and skips `.listOrphan` when already in `pendingItems`.
        let liveUnkept = AccountLifecycle.State(
            vault: [Self.t2: .init(.toAsk, Self.a)],
            pendingItems: [],
            unreadable: [.pendingList]
        )
        #expect(AccountLifecycle.plan(liveUnkept, .answered(tokenID: Self.t2, word: .live)) == [
            .init(.keepPending(Self.t2), onFailure: .continueAndOwe),
        ])
        let liveKept = AccountLifecycle.State(
            vault: [Self.t2: .init(.toAsk, Self.a)],
            pendingItems: [Self.t2],
            unreadable: [.pendingList]
        )
        #expect(AccountLifecycle.plan(liveKept, .answered(tokenID: Self.t2, word: .live)).isEmpty)

        // Adoption succeeds when `.pendingList` is unreadable and cannot decide an interrupted erase:
        // signed out, invalid session without `.session`, or interrupted Sign Out already in `pendingItems`.
        let signedOut = AccountLifecycle.State(
            session: nil,
            vault: [Self.t3: .init(.toAsk, Self.b), Self.t4: .init(.toAsk, Self.b)],
            pendingItems: [Self.t3],
            liveTokens: [Self.t3, Self.t4],
            unreadable: [.pendingList],
            sessionEpoch: 1
        )
        #expect(AccountLifecycle.plan(signedOut, .signIn(account: Self.a, tokenID: Self.t2)) == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.checkJoinedKeyNotes(account: Self.a), onFailure: .abort),
            .init(.writeSession(account: Self.a, tokenID: Self.t2, expectedEpoch: 1), onFailure: .abort),
            .init(.keepPending(Self.t4), onFailure: .continueAndOwe),
            .init(.forget(except: Self.a, expectedEpoch: 2), onFailure: .continueAndOwe),
        ])

        let invalidNoItem = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: false),
            sessionItemTokenID: nil,
            unreadable: [.pendingList],
            sessionEpoch: 1
        )
        #expect(AccountLifecycle.plan(invalidNoItem, .signIn(account: Self.a, tokenID: Self.t2)) == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.checkJoinedKeyNotes(account: Self.a), onFailure: .abort),
            .init(.writeSession(account: Self.a, tokenID: Self.t2, expectedEpoch: 1), onFailure: .abort),
            .init(.forget(except: Self.a, expectedEpoch: 2), onFailure: .continueAndOwe),
        ])

        let adoptInterrupted = AccountLifecycle.plan(interrupted, .signIn(account: Self.a, tokenID: Self.t4))
        #expect(adoptInterrupted == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.erase(deleteAccountKey: false, expected: expectedErase), onFailure: .abort),
            .init(.checkJoinedKeyNotes(account: Self.a), onFailure: .abort),
            .init(.writeSession(account: Self.a, tokenID: Self.t4, expectedEpoch: 3), onFailure: .abort),
            .init(.forget(except: Self.a, expectedEpoch: 4), onFailure: .continueAndOwe),
        ])

        // Adoption still aborts when `.pendingList` decides whether a leftover `.session` item is
        // an interrupted Sign Out that must be erased first.
        let unknownInterrupted = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            pendingItems: [],
            unreadable: [.pendingList]
        )
        #expect(AccountLifecycle.plan(unknownInterrupted, .signIn(account: Self.a, tokenID: Self.t4)) == [
            .init(.fail(.unreadableState), onFailure: .abort),
        ])
    }

    // MARK: Explicit regression tests for findings 1-4 and 7

    @Test func finding1SignOutInterleavedWithSignInPreservesNewSession() async throws {
        // Test across multiple scheduler seeds so both pre-gate and in-gate interleavings run.
        for seed in UInt64(1)...UInt64(12) {
            let harness = ModelHarness(rng: SeededRNG(state: seed &* 0x9E37_79B9_7F4A_7C15 &+ 1))
            let (_, oldTokenID) = await harness.signInNewSession(account: Self.a)
            let (_, newTokenID) = await harness.runOverlappingSignOutAndSignIn(account: Self.a)

            // The new session is never destroyed by the racing Sign Out.
            #expect(await harness.currentSessionTokenID() == newTokenID, "seed \(seed): Sign Out destroyed newer session")
            #expect(await harness.durableSessionAccount() == Self.a, "seed \(seed): session file lost")
            // After a fault-free start, the old session is no longer live on the server and invariants hold.
            try await harness.runCleanStartAndAssert(note: "finding1 signOut+signIn seed \(seed)")
            #expect(await harness.isLiveOnServer(oldTokenID) == false, "seed \(seed): old session stayed live")
            #expect(await harness.isLiveOnServer(newTokenID) == true, "seed \(seed): new session was signed out")
        }
    }

    @Test func finding1StatusCheckAnsweredInterleavedWithSignInPreservesNewSession() async throws {
        for seed in UInt64(1)...UInt64(8) {
            let harness = ModelHarness(rng: SeededRNG(state: seed &* 0x517C_C1B7_2722_0A95 &+ 7))
            let newTokenID = try await harness.runOverlappingAccountDeletedCheckAndSignIn(oldAccount: Self.a, newAccount: Self.b)
            #expect(await harness.currentSessionTokenID() == newTokenID, "seed \(seed): stale account_deleted erased new session")
            #expect(await harness.durableSessionAccount() == Self.b, "seed \(seed): B's session file disappeared")
            try await harness.runCleanStartAndAssert(note: "finding1 statusCheck+signIn seed \(seed)")
        }
    }

    @Test func finding2TransientSessionReadFailureAtSignOutNeverSuppressesPendingSignOut() async throws {
        let harness = ModelHarness(rng: SeededRNG(state: 0x2002))
        let (_, tokenA) = await harness.signInNewSession(account: Self.a)

        // Refuse `.session` read ONCE (right at Sign Out's `lifecycleState()` snapshot); every
        // subsequent Keychain operation succeeds.
        harness.faultController.setOneShotReadSessionRefusal(true)
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await harness.runSignOutFromCurrentEpoch()
        }
        // Because Sign Out aborted on the unknown `.session` fact, A's session was NOT erased.
        #expect(await harness.durableSessionAccount() == Self.a)
        #expect(await harness.currentSessionTokenID() == tokenA)

        // Now Sign Out succeeds cleanly, keeps `tokenA` pending, B signs in and forgets A's vault
        // entry, and a clean start confirms A's session is ended on the server (I2).
        try await harness.runSignOutFromCurrentEpoch()
        _ = await harness.signInNewSession(account: Self.b)
        try await harness.runCleanStartAndAssert(note: "finding2 transient session read refusal")
        #expect(await harness.isLiveOnServer(tokenA) == false, "I2: A's signed-out session stayed live on server")
    }

    @Test func finding3DeleteAccountRetryAfterAnotherAccountSignsOutKeepsLaterProof() async throws {
        let harness = ModelHarness(rng: SeededRNG(state: 0x3003))
        _ = await harness.signInNewSession(account: Self.a)

        // Delete Account A fails Keychain cleanup on A's account key -> leaves `[A: .wholeVault]`.
        harness.faultController.setRefuseDeleteAccountKey(Self.a)
        try await harness.runDeleteAccount(account: Self.a)
        #expect(await harness.pendingDeleteScope(for: Self.a) == .wholeVault)

        // B signs in -> `.scopePendingDeletes` turns A's pending deletion to `.accountOnly` before writing B's session.
        let (_, tokenB) = await harness.signInNewSession(account: Self.b)
        #expect(await harness.pendingDeleteScope(for: Self.a) == .accountOnly)

        // B gets a proof from a remote Start Fresh and hears it, then B signs out (`session == nil`).
        try await harness.simulateRemoteStartFresh(hearImmediately: true)
        try await harness.runSignOutFromCurrentEpoch()
        #expect(await harness.durableSessionAccount() == nil)

        // Keychain recovers; fault-free `.start` finishes A's account-scoped cleanup WITHOUT wiping B's proof.
        harness.faultController.setRefuseDeleteAccountKey(nil)
        try await harness.runCleanStartAndAssert(note: "finding3 scoped delete retry")
        #expect(await harness.phoneHoldsToken(tokenB), "I1: A's Delete Account retry wiped B's proof")
        #expect(await harness.hasAccountKey(Self.a) == false, "I3: A's account key remained")
    }

    @Test func finding4PendingDeleteWriteRefusedKeepsRecoverableReferenceAndRecovers() async throws {
        let harness = ModelHarness(rng: SeededRNG(state: 0x4004))
        let (_, tokenA) = await harness.signInNewSession(account: Self.a)

        // Refuse writing `pending-deletes.json` during Delete Account.
        harness.faultController.setRefusePendingDeletesWrite(true)
        await #expect(throws: ModelFaultError.pendingDeletesWrite) {
            try await harness.runDeleteAccount(account: Self.a)
        }
        // Nothing was erased: session file and `.session` stay as the recoverable reference.
        #expect(await harness.durableSessionAccount() == Self.a)
        #expect(await harness.currentSessionTokenID() == tokenA)

        // Disk recovers; next fault-free start recovers via the surviving reference and deletes A's keys.
        harness.faultController.setRefusePendingDeletesWrite(false)
        try await harness.runCleanStartAndAssert(note: "finding4 pending delete write refused")
        #expect(await harness.durableSessionAccount() == nil)
        #expect(await harness.hasAccountKey(Self.a) == false, "I3: A's account key remained after recovery")
    }

    @Test func finding4CrashBetweenRecordingAndDeleteEverythingRecovers() async throws {
        // Subcase A: crash right after `.recordPendingDelete` (before `.erase`).
        let harnessA = ModelHarness(rng: SeededRNG(state: 0x400A))
        _ = await harnessA.signInNewSession(account: Self.a)
        harnessA.faultController.setCrashTrigger(.afterRecordPendingDelete)
        _ = try? await harnessA.runDeleteAccount(account: Self.a)
        await harnessA.rebootFromDurableStorage()
        #expect(await harnessA.durableSessionAccount() == Self.a, "crash before erase left session file")
        #expect(await harnessA.pendingDeleteScope(for: Self.a) == .wholeVault)
        try await harnessA.runCleanStartAndAssert(note: "finding4 crash after recordPendingDelete")
        #expect(await harnessA.durableSessionAccount() == nil)
        #expect(await harnessA.hasAccountKey(Self.a) == false)

        // Subcase B: crash right after `.erase` (before `.deleteEverything`).
        let harnessB = ModelHarness(rng: SeededRNG(state: 0x400B))
        _ = await harnessB.signInNewSession(account: Self.a)
        harnessB.faultController.setCrashTrigger(.afterErase)
        _ = try? await harnessB.runDeleteAccount(account: Self.a)
        await harnessB.rebootFromDurableStorage()
        #expect(await harnessB.durableSessionAccount() == nil, "crash after erase cleared session file")
        #expect(await harnessB.pendingDeleteScope(for: Self.a) == .wholeVault)
        #expect(await harnessB.hasAccountKey(Self.a) == true, "crash before deleteEverything left account key")
        try await harnessB.runCleanStartAndAssert(note: "finding4 crash after erase")
        #expect(await harnessB.hasAccountKey(Self.a) == false)
    }

    @Test func startFreshErrorsDistinguishOverflowFromUnreadableKeychain() async throws {
        let harness = ModelHarness(rng: SeededRNG(state: 0x7007))
        _ = await harness.signInNewSession(account: Self.a)
        await harness.injectOverflowCandidates()

        // Unresolved overflow (network offline) -> `.offline`, nothing sent.
        harness.faultController.setForceNetworkOffline(true)
        await harness.assertStartFreshFails(expected: .offline, note: "overflow offline")
        harness.faultController.setForceNetworkOffline(false)

        // Unreadable Keychain (listing refused) -> `.server(code: "keychain")`, nothing sent.
        harness.faultController.setRefuseVaultListing(true)
        await harness.assertStartFreshFails(expected: .server(code: "keychain"), note: "listing refused")
        harness.faultController.setRefuseVaultListing(false)

        // Unreadable Keychain (read refused) -> `.server(code: "keychain")`, nothing sent.
        harness.faultController.setRefuseVaultRead(true)
        await harness.assertStartFreshFails(expected: .server(code: "keychain"), note: "vault read refused")
        harness.faultController.setRefuseVaultRead(false)
    }

    // MARK: Property test (40 seeds, >= 50 steps each, per-op faults, crashes, overlapping runs)

    @Test(arguments: 0..<40)
    func theLifecycleKeepsItsPromises(seed: Int) async throws {
        let rng = SeededRNG(state: UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 &+ 0x517C_C1B7_2722_0A95)
        let harness = ModelHarness(rng: rng)
        try await harness.runSequence(seed: seed, steps: 55)
    }
}

// MARK: - Property test model, per-operation fault controller, crash model, and deterministic scheduler

private struct SeededRNG: RandomNumberGenerator, Sendable {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextBytes32() -> Data {
        var out = Data(capacity: 32)
        for _ in 0..<4 {
            var v = next().littleEndian
            withUnsafeBytes(of: &v) { out.append(contentsOf: $0) }
        }
        return out
    }

    mutating func nextID16() -> ID16 {
        ID16(nextBytes32().prefix(16))!
    }
}

private enum ModelFaultError: Error, Equatable {
    case pendingListRead
    case pendingListWrite
    case pendingDeletesRead
    case pendingDeletesWrite
    case sessionFileWrite
    case network
}

private enum ModelCrashError: Error {
    case crashed
}

private enum CrashTrigger: Equatable, Sendable {
    case afterRecordPendingDelete
    case afterErase
    case afterKeepPending
}

private enum HarnessSchedulerContext {
    @TaskLocal static var taskID: Int?
    @TaskLocal static var holdsGate = false
}

/// Decides faults independently for every individual Keychain, file, and network operation, plus
/// scripted single-shot faults and mid-operation crash triggers.
private final class OperationFaultController: @unchecked Sendable {
    private let lock = NSLock()
    private var rng: SeededRNG
    private var randomEnabled = false
    private var randomRatePercent: UInt64 = 12
    private var oneShotReadSessionRefusal = false
    private var refuseDeleteAccountKey: ID16?
    private var refusePendingDeletesWrite = false
    private var refuseVaultListing = false
    private var refuseVaultRead = false
    private var forceNetworkOffline = false
    private var crashTrigger: CrashTrigger?
    private var crashCountdown: Int?
    private var sawKeychainReadFailureFlag = false
    private var bypassed = false

    init(seed: UInt64) {
        self.rng = SeededRNG(state: seed ^ 0xA5A5_5A5A_1234_5678)
    }

    func setRandomEnabled(_ enabled: Bool, ratePercent: UInt64 = 12) {
        lock.withLock {
            randomEnabled = enabled
            randomRatePercent = ratePercent
        }
    }

    func setOneShotReadSessionRefusal(_ value: Bool) {
        lock.withLock { oneShotReadSessionRefusal = value }
    }

    func setRefuseDeleteAccountKey(_ account: ID16?) {
        lock.withLock { refuseDeleteAccountKey = account }
    }

    func setRefusePendingDeletesWrite(_ value: Bool) {
        lock.withLock { refusePendingDeletesWrite = value }
    }

    func setRefuseVaultListing(_ value: Bool) {
        lock.withLock { refuseVaultListing = value }
    }

    func setRefuseVaultRead(_ value: Bool) {
        lock.withLock { refuseVaultRead = value }
    }

    func setForceNetworkOffline(_ value: Bool) {
        lock.withLock { forceNetworkOffline = value }
    }

    func setCrashTrigger(_ trigger: CrashTrigger?) {
        lock.withLock { crashTrigger = trigger }
    }

    func setCrashCountdown(_ count: Int?) {
        lock.withLock { crashCountdown = count }
    }

    func clearAllFaults() {
        lock.withLock {
            randomEnabled = false
            oneShotReadSessionRefusal = false
            refuseDeleteAccountKey = nil
            refusePendingDeletesWrite = false
            refuseVaultListing = false
            refuseVaultRead = false
            forceNetworkOffline = false
            crashTrigger = nil
            crashCountdown = nil
        }
    }

    func resetKeychainReadFailureFlag() {
        lock.withLock { sawKeychainReadFailureFlag = false }
    }

    var sawKeychainReadFailure: Bool {
        lock.withLock { sawKeychainReadFailureFlag }
    }

    func withoutFaults<T>(_ body: () throws -> T) rethrows -> T {
        let prev = lock.withLock { () -> Bool in
            let old = bypassed
            bypassed = true
            return old
        }
        defer { lock.withLock { bypassed = prev } }
        return try body()
    }

    private func rollLocked() -> Bool {
        guard !bypassed, randomEnabled else { return false }
        return rng.next() % 100 < randomRatePercent
    }

    func shouldFailRead(_ item: SecretItem) -> Bool {
        lock.withLock {
            if bypassed { return false }
            if case .session = item, oneShotReadSessionRefusal {
                oneShotReadSessionRefusal = false
                return true
            }
            if case .resetProof = item, refuseVaultRead {
                sawKeychainReadFailureFlag = true
                return true
            }
            let failed = rollLocked()
            if failed, case .resetProof = item {
                sawKeychainReadFailureFlag = true
            }
            return failed
        }
    }

    func shouldFailWrite(_ item: SecretItem) -> Bool {
        lock.withLock {
            if bypassed { return false }
            return rollLocked()
        }
    }

    func shouldFailDelete(_ item: SecretItem) -> Bool {
        lock.withLock {
            if bypassed { return false }
            if let blocked = refuseDeleteAccountKey {
                switch item {
                case .accountKey(let id) where id == blocked,
                     .syncedAccountKey(let id, _) where id == blocked,
                     .localAccountKey(let id) where id == blocked,
                     .keptAccountKey(let id, _) where id == blocked,
                     .pendingAccountKey(let id) where id == blocked:
                    return true
                default:
                    break
                }
            }
            return rollLocked()
        }
    }

    func shouldFailVaultListing() -> Bool {
        lock.withLock {
            if bypassed { return false }
            if refuseVaultListing {
                sawKeychainReadFailureFlag = true
                return true
            }
            let failed = rollLocked()
            if failed { sawKeychainReadFailureFlag = true }
            return failed
        }
    }

    func shouldFailSignOutListing() -> Bool {
        lock.withLock {
            if bypassed { return false }
            return rollLocked()
        }
    }

    func shouldFailPendingListRead() -> Bool {
        lock.withLock { rollLocked() }
    }

    func shouldFailPendingListWrite() -> Bool {
        lock.withLock { rollLocked() }
    }

    func shouldFailPendingDeletesRead() -> Bool {
        lock.withLock { rollLocked() }
    }

    func shouldFailPendingDeletesWrite() -> Bool {
        lock.withLock {
            if bypassed { return false }
            if refusePendingDeletesWrite { return true }
            return rollLocked()
        }
    }

    func shouldFailSessionFileWrite() -> Bool {
        lock.withLock { rollLocked() }
    }

    func shouldFailNetwork() -> Bool {
        lock.withLock {
            if bypassed { return false }
            if forceNetworkOffline { return true }
            guard randomEnabled else { return false }
            return rng.next() % 100 < (randomRatePercent * 2)
        }
    }

    func checkCrash(after trigger: CrashTrigger? = nil) -> Bool {
        lock.withLock {
            if bypassed { return false }
            if let trigger, crashTrigger == trigger {
                crashTrigger = nil
                return true
            }
            if let count = crashCountdown {
                if count <= 1 {
                    crashCountdown = nil
                    return true
                }
                crashCountdown = count - 1
            }
            return false
        }
    }
}

private struct DurableSession: Equatable, Sendable {
    var account: ID16
    var tokenID: ID16?
    var invalid: Bool
}

private struct HarnessStatusSnapshot: Sendable {
    var tokens: [ID16: Data] = [:]
    var generation: Int = 0
    var epoch: Int = 0
    var account: ID16?
    var check: Data?
}

/// Per-transition driver mirroring `LifecycleDriver` on `MessagesEngine`, so overlapping runs on
/// the same `ModelHarness` keep isolated per-run snapshots and inputs.
private final class HarnessDriver: AccountLifecycleExecutor, @unchecked Sendable {
    private let lock = NSLock()
    let harness: ModelHarness
    let adoptRaw: Data?
    let endedToken: (id: ID16, raw: Data)?
    let expectedEpoch: Int?
    let startFreshCheck: (epoch: Int, tokenID: ID16)?
    private var statusSnapshotValue = HarnessStatusSnapshot()
    private var signOutRawMap: [ID16: Data] = [:]
    private var startFreshTokensValue: [Data]?
    private var startFreshProofIDsAtReadValue: Set<ID16> = []
    private var erasedLiveTokenIDValue: ID16?
    private var plannedPendingFolderEraseValue: Bool? = false

    init(
        harness: ModelHarness,
        adoptRaw: Data? = nil,
        endedToken: (id: ID16, raw: Data)? = nil,
        expectedEpoch: Int? = nil,
        startFreshCheck: (epoch: Int, tokenID: ID16)? = nil
    ) {
        self.harness = harness
        self.adoptRaw = adoptRaw
        self.endedToken = endedToken
        self.expectedEpoch = expectedEpoch
        self.startFreshCheck = startFreshCheck
    }

    func runLocalPrefix(for event: AccountLifecycle.Event) async throws -> [AccountLifecycle.PlannedStep] {
        try await harness.runLocalPrefix(for: event, driver: self)
    }

    func runLocalSteps(_ steps: [AccountLifecycle.PlannedStep]) async throws {
        try await harness.runLocalSteps(steps, driver: self)
    }

    func beginStatusCheck(ids: [ID16]) async -> AccountLifecycle.StatusContext {
        await harness.beginStatusCheck(ids: ids, driver: self)
    }

    func fetchStatus(of id: ID16, context: AccountLifecycle.StatusContext) async -> AccountLifecycle.StatusReply? {
        await harness.fetchStatus(of: id, context: context, driver: self)
    }

    func finishStatusCheck(
        id: ID16,
        reply: AccountLifecycle.StatusReply,
        context: AccountLifecycle.StatusContext
    ) async -> Bool {
        await harness.finishStatusCheck(id: id, reply: reply, context: context, driver: self)
    }

    func prepareSignOutOnServer(_ id: ID16) async throws -> AccountLifecycle.SignOutTicket? {
        try await harness.prepareSignOutOnServer(id, driver: self)
    }

    func performSignOutOnServer(_ ticket: AccountLifecycle.SignOutTicket) async -> AccountLifecycle.SignOutConfirmation? {
        await harness.performSignOutOnServer(ticket, driver: self)
    }

    func finishSignOutOnServer(
        ticket: AccountLifecycle.SignOutTicket,
        confirmation: AccountLifecycle.SignOutConfirmation?
    ) async {
        await harness.finishSignOutOnServer(ticket: ticket, confirmation: confirmation, driver: self)
    }

    func logContinueError(_ step: AccountLifecycle.Step, _ error: any Error) {}

    func setStatusSnapshot(_ snapshot: HarnessStatusSnapshot) {
        lock.withLock { statusSnapshotValue = snapshot }
    }

    func statusSnapshot() -> HarnessStatusSnapshot {
        lock.withLock { statusSnapshotValue }
    }

    func setSignOutRaw(_ raw: Data, for id: ID16) {
        lock.withLock { signOutRawMap[id] = raw }
    }

    func signOutRaw(for id: ID16) -> Data? {
        lock.withLock { signOutRawMap[id] }
    }

    func rawToken(for id: ID16) -> Data? {
        if let endedToken, endedToken.id == id { return endedToken.raw }
        return lock.withLock { signOutRawMap[id] ?? statusSnapshotValue.tokens[id] }
    }

    func setStartFreshTokens(_ tokens: [Data], proofIDsAtRead: Set<ID16>) {
        lock.withLock {
            startFreshTokensValue = tokens
            startFreshProofIDsAtReadValue = proofIDsAtRead
        }
    }

    func startFreshTokens() -> [Data]? {
        lock.withLock { startFreshTokensValue }
    }

    func startFreshProofIDsAtRead() -> Set<ID16> {
        lock.withLock { startFreshProofIDsAtReadValue }
    }

    func noteErasedLiveToken(_ id: ID16) {
        lock.withLock { erasedLiveTokenIDValue = id }
    }

    func erasedLiveTokenID() -> ID16? {
        lock.withLock { erasedLiveTokenIDValue }
    }

    func setPlannedPendingFolderErase(_ value: Bool?) {
        lock.withLock { plannedPendingFolderEraseValue = value }
    }

    func plannedPendingFolderErase() -> Bool? {
        lock.withLock { plannedPendingFolderEraseValue }
    }
}

/// Drives `AccountLifecycle.run` over `InMemorySecretStore`, `ResetProofVault`, durable files,
/// volatile engine memory, a FIFO lifecycle gate, a deterministic cooperative scheduler for
/// overlapping transitions, and an in-memory model server, verifying I1-I4 after every step and
/// after every fault-free `.start`.
private actor ModelHarness {
    enum ServerEnded: Equatable, Sendable {
        case proof(account: ID16, endedMs: UInt64)
        case removed
        case expired
        case accountDeleted
        case cannotSay
    }

    var rng: SeededRNG
    let store = InMemorySecretStore()
    let faultController: OperationFaultController
    var vault: ResetProofVault { ResetProofVault(store) }

    // Durable phone files (survive crashes).
    var durableSessionFile: DurableSession?
    var durableStoreFilesPresent = false
    var durablePendingList: [ID16] = []
    var durablePendingDeletes: [ID16: AccountLifecycle.PendingDelete] = [:]
    var durablePendingFolderErase = false

    // Volatile engine memory (dropped and rebuilt on every crash).
    var session: DurableSession?
    var inMemoryToken: Data?
    var sessionItemUnreadable = false
    var liveTokens: Set<ID16> = []
    var signingOutIDs: Set<ID16> = []
    var vaultGeneration = 0
    var sessionEpoch = 0
    var processDead = false

    // FIFO lifecycle gate (mirrors `MessagesEngine`).
    var gateHeld = false
    var gateWaiters: [(taskID: Int?, cont: CheckedContinuation<Void, Never>)] = []

    // Deterministic cooperative scheduler for overlapping runs.
    var schedulerActive = false
    var schedulerExpected = 0
    var schedulerReady: [Int: CheckedContinuation<Void, Never>] = [:]
    var schedulerBlocked: Set<Int> = []
    var schedulerDone: Set<Int> = []

    // Model server.
    var clockMs: UInt64 = 100_000
    var activeAccounts: [ID16] = []
    var liveSessions: [ID16: ID16] = [:]
    var endedSessions: [ID16: ServerEnded] = [:]
    var currentRunProof: [ID16: ID16] = [:]
    var serverMs: UInt64 = 10_000
    var signOutCounts: [ID16: Int] = [:]
    var startFreshSent: [(account: ID16, tokens: [ID16])] = []
    var rawByID: [ID16: Data] = [:]

    // Oracle bookkeeping for I1-I4.
    var trackedProofs: [ID16: Set<ID16>] = [:]
    var proofEndedMs: [ID16: UInt64] = [:]
    var signedOutTokens: Set<ID16> = []
    var deletedAccounts: Set<ID16> = []

    init(rng: SeededRNG) {
        var localRNG = rng
        let a = localRNG.nextID16()
        let b = localRNG.nextID16()
        let controller = OperationFaultController(seed: localRNG.next())
        self.rng = localRNG
        self.faultController = controller
        self.activeAccounts = [a, b]

        // Assign explicit `@Sendable` closures without ternaries (Swift 6 type-checker requirement).
        let readHook: @Sendable (SecretItem) -> Bool = { item in
            controller.shouldFailRead(item)
        }
        let writeHook: @Sendable (SecretItem) -> Bool = { item in
            controller.shouldFailWrite(item)
        }
        let deleteHook: @Sendable (SecretItem) -> Bool = { item in
            controller.shouldFailDelete(item)
        }
        let listingHook: @Sendable () -> Bool = {
            controller.shouldFailVaultListing()
        }
        let signOutListingHook: @Sendable () -> Bool = {
            controller.shouldFailSignOutListing()
        }
        store.refusesRead = readHook
        store.refusesWrite = writeHook
        store.refusesDelete = deleteHook
        store.refusesListing = listingHook
        store.refusesSignOutListing = signOutListingHook
    }

    // MARK: FIFO gate & deterministic cooperative scheduler

    private func scheduleNext() {
        let keys = schedulerReady.keys.sorted()
        guard !keys.isEmpty else { return }
        let pick = keys[Int(rng.next() % UInt64(keys.count))]
        if let cont = schedulerReady.removeValue(forKey: pick) {
            cont.resume()
        }
    }

    func schedulerJoin(_ id: Int) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            schedulerReady[id] = cont
            if schedulerReady.count == schedulerExpected {
                scheduleNext()
            }
        }
    }

    func schedulerYield() async {
        guard schedulerActive, let id = HarnessSchedulerContext.taskID else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            schedulerReady[id] = cont
            scheduleNext()
        }
    }

    func schedulerFinish(_ id: Int) {
        guard schedulerActive else { return }
        schedulerDone.insert(id)
        scheduleNext()
    }

    private func enterGate() async -> Bool {
        if HarnessSchedulerContext.holdsGate {
            return false
        }
        if gateHeld {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                gateWaiters.append((taskID: HarnessSchedulerContext.taskID, cont: cont))
                if schedulerActive, let id = HarnessSchedulerContext.taskID {
                    schedulerBlocked.insert(id)
                    scheduleNext()
                }
            }
        } else {
            gateHeld = true
        }
        return true
    }

    private func leaveGate() {
        if !gateWaiters.isEmpty {
            let next = gateWaiters.removeFirst()
            if schedulerActive, let nextID = next.taskID {
                schedulerBlocked.remove(nextID)
                schedulerReady[nextID] = next.cont
            } else {
                next.cont.resume()
            }
        } else {
            gateHeld = false
        }
    }

    func runOverlapping(
        _ first: @escaping @Sendable (ModelHarness) async -> Void,
        _ second: @escaping @Sendable (ModelHarness) async -> Void
    ) async {
        schedulerActive = true
        schedulerExpected = 2
        schedulerReady = [:]
        schedulerBlocked = []
        schedulerDone = []
        let harness = self
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await HarnessSchedulerContext.$taskID.withValue(0) {
                    await harness.schedulerJoin(0)
                    await first(harness)
                    await harness.schedulerFinish(0)
                }
            }
            group.addTask {
                await HarnessSchedulerContext.$taskID.withValue(1) {
                    await harness.schedulerJoin(1)
                    await second(harness)
                    await harness.schedulerFinish(1)
                }
            }
            await group.waitForAll()
        }
        schedulerActive = false
        schedulerExpected = 0
        schedulerReady = [:]
        schedulerBlocked = []
        schedulerDone = []
    }

    // MARK: Crash and durable-storage rebuild

    /// Drops every piece of volatile engine memory and rebuilds from durable Keychain + files,
    /// mirroring a fresh `MessagesEngine.bootOnce()`.
    func rebootFromDurableStorage() {
        processDead = false
        liveTokens = []
        signingOutIDs = []
        inMemoryToken = nil
        sessionItemUnreadable = false
        sessionEpoch = 0
        vaultGeneration = 0
        gateHeld = false
        gateWaiters = []

        session = durableSessionFile
        reconcileSessionItem(duringBoot: true)
    }

    private func reconcileSessionItem(duringBoot: Bool = false) {
        guard duringBoot || sessionItemUnreadable else { return }
        let sessionAwaitsDeleteErase = session.map {
            if let record = durablePendingDeletes[$0.account] { return !(record.scope == .accountOnly && record.localErased) }
            return false
        } ?? false
        if durablePendingFolderErase || sessionAwaitsDeleteErase {
            sessionItemUnreadable = false
            let liveSweep = session.map { !$0.invalid } == true
            try? vault.sweep(holder: { self.holder(for: $0) }, liveSession: liveSweep, nowMs: clockMs)
            return
        }
        let readSession = Result { try store.read(.session) }
        switch readSession {
        case .failure:
            if session != nil { sessionItemUnreadable = true }
        case .success:
            sessionItemUnreadable = false
        }
        let liveSweep = session.map { !$0.invalid } == true
        try? vault.sweep(holder: { self.holder(for: $0) }, liveSession: liveSweep, nowMs: clockMs)
        guard session != nil else { return }
        switch readSession {
        case .failure:
            sessionItemUnreadable = true
            return
        case .success(let raw):
            let signingOut: Bool = raw.flatMap(AccountLifecycle.tokenID(of:)).map { id in
                let listed = (try? readPendingListFile())?.contains(id) == true
                let itemPresent = ((try? store.signOutTokenIDs()) ?? []).contains(id)
                return listed || itemPresent
            } ?? false
            if signingOut {
                let driver = HarnessDriver(harness: self)
                let state = lifecycleState()
                do {
                    _ = try AccountLifecycle.executeLocalPrefix(
                        state: state,
                        event: .signOut,
                        perform: { try self.performStepSync($0, driver: driver) },
                        onContinueError: { _, _ in }
                    )
                    if let erasedID = driver.erasedLiveTokenID(), liveSessions[erasedID] != nil {
                        signedOutTokens.insert(erasedID)
                    }
                } catch {
                    if !processDead {
                        session?.invalid = true
                        _ = writeSessionFile(session)
                    }
                }
                return
            }
            inMemoryToken = session?.invalid == true ? nil : raw
            if inMemoryToken == nil {
                if raw == nil, session?.invalid != true {
                    session?.invalid = true
                    _ = writeSessionFile(session)
                }
                session?.invalid = true
            }
        }
    }

    // MARK: Durable file helpers (with per-op faults)

    private func readPendingListFile() throws -> [ID16] {
        if faultController.shouldFailPendingListRead() { throw ModelFaultError.pendingListRead }
        return durablePendingList
    }

    private func writePendingListFile(_ ids: [ID16]) throws {
        if faultController.shouldFailPendingListWrite() { throw ModelFaultError.pendingListWrite }
        durablePendingList = ids
    }

    private func readPendingDeletesFile() throws -> [ID16: AccountLifecycle.PendingDelete] {
        if faultController.shouldFailPendingDeletesRead() { throw ModelFaultError.pendingDeletesRead }
        return durablePendingDeletes
    }

    private func writePendingDeletesFile(_ deletes: [ID16: AccountLifecycle.PendingDelete]) throws {
        if faultController.shouldFailPendingDeletesWrite() { throw ModelFaultError.pendingDeletesWrite }
        durablePendingDeletes = deletes
    }

    private func localFiles() -> AccountLifecycle.LocalFiles {
        AccountLifecycle.LocalFiles(
            sessionFilePresent: durableSessionFile != nil,
            sessionFileAccount: durableSessionFile?.account,
            storeFilesPresent: durableStoreFilesPresent
        )
    }

    @discardableResult
    private func writeSessionFile(_ next: DurableSession?) -> Bool {
        if faultController.shouldFailSessionFileWrite() { return false }
        durableSessionFile = next
        return true
    }

    // MARK: Model helpers

    private func makeToken() -> (id: ID16, raw: Data) {
        let raw = rng.nextBytes32()
        let id = AccountLifecycle.tokenID(of: raw)!
        rawByID[id] = raw
        return (id, raw)
    }

    private func nextServerMs() -> UInt64 {
        serverMs += 10
        return serverMs
    }

    private func ensureAccountKeyExists(for account: ID16) {
        faultController.withoutFaults {
            if (try? store.read(.accountKey(account))) == nil {
                try? store.write(.accountKey(account), AccountKey().signing.seed)
            }
        }
    }

    private func holder(for raw: Data) -> ResetProofVault.Holder {
        guard let s = session else { return .none }
        let itemID = (try? store.read(.session)).flatMap { $0 }.flatMap(AccountLifecycle.tokenID(of:))
        let rawID = AccountLifecycle.tokenID(of: raw)
        return ResetProofVault.Holder(
            fileAccount: s.account,
            fileNamesToken: s.tokenID != nil && rawID == s.tokenID,
            fileNamesSignedIn: s.tokenID != nil && itemID == s.tokenID
        )
    }

    private func tokenBytes(for id: ID16) -> Data? {
        if let inMemoryToken, AccountLifecycle.tokenID(of: inMemoryToken) == id { return inMemoryToken }
        if let raw = (try? store.read(.session)).flatMap({ $0 }), AccountLifecycle.tokenID(of: raw) == id { return raw }
        if let raw = (try? vault.token(withID: id)).flatMap({ $0 }) { return raw }
        if let raw = (try? store.read(.signOutToken(id))).flatMap({ $0 }), AccountLifecycle.tokenID(of: raw) == id { return raw }
        return nil
    }

    // MARK: Public test inspection & explicit scenario helpers

    func currentSessionTokenID() -> ID16? {
        faultController.withoutFaults {
            (try? store.read(.session)).flatMap { $0 }.flatMap(AccountLifecycle.tokenID(of:))
        }
    }

    func durableSessionAccount() -> ID16? {
        durableSessionFile?.account
    }

    func pendingDeleteScope(for account: ID16) -> AccountLifecycle.DeletionScope? {
        durablePendingDeletes[account]?.scope
    }

    func isLiveOnServer(_ id: ID16) -> Bool {
        liveSessions[id] != nil
    }

    func hasAccountKey(_ account: ID16) -> Bool {
        faultController.withoutFaults {
            (try? store.read(.accountKey(account))).flatMap { $0 } != nil
        }
    }

    func phoneHoldsToken(_ id: ID16) -> Bool {
        (try? phoneHolds(id)) ?? false
    }

    func currentEraseExpectation() -> AccountLifecycle.EraseExpectation {
        let itemID = currentSessionTokenID()
        return AccountLifecycle.EraseExpectation(
            account: session?.account,
            sessionItemTokenID: itemID,
            sessionFileTokenID: session?.tokenID,
            sessionEpoch: sessionEpoch
        )
    }

    func executeStepDirectly(_ step: AccountLifecycle.Step) throws {
        let driver = HarnessDriver(harness: self)
        try performStepSync(step, driver: driver)
    }

    @discardableResult
    func signInNewSession(account: ID16) async -> (raw: Data, id: ID16) {
        ensureAccountKeyExists(for: account)
        let (id, raw) = makeToken()
        liveSessions[id] = account
        let driver = HarnessDriver(harness: self, adoptRaw: raw)
        let event: AccountLifecycle.Event = (session != nil && session?.account != account)
            ? .confirmSwitch(to: account, tokenID: id)
            : .signIn(account: account, tokenID: id)
        try? await AccountLifecycle.run(event, on: driver)
        return (raw, id)
    }

    func runSignOutFromCurrentEpoch() async throws {
        let epoch = sessionEpoch
        let driver = HarnessDriver(harness: self, expectedEpoch: epoch)
        try await AccountLifecycle.run(.signOut, on: driver)
        if let erasedID = driver.erasedLiveTokenID(), liveSessions[erasedID] != nil {
            signedOutTokens.insert(erasedID)
        }
    }

    func runDeleteAccount(account: ID16) async throws {
        deleteAccountOnServer(account)
        let askedGeneration = sessionEpoch
        let driver = HarnessDriver(harness: self)
        try await AccountLifecycle.run(.deleteAccount(account: account, askedGeneration: askedGeneration), on: driver)
    }

    func runOverlappingSignOutAndSignIn(account: ID16) async -> (oldID: ID16, newID: ID16) {
        let oldID = currentSessionTokenID()!
        let signOutEpoch = sessionEpoch
        ensureAccountKeyExists(for: account)
        let (newID, newRaw) = makeToken()
        liveSessions[newID] = account

        await runOverlapping(
            { harness in
                // Pre-gate flush suspension point (models `flushBeforeSignOut`).
                await harness.schedulerYield()
                let driver = HarnessDriver(harness: harness, expectedEpoch: signOutEpoch)
                do {
                    try await AccountLifecycle.run(.signOut, on: driver)
                    if let erasedID = driver.erasedLiveTokenID() {
                        await harness.noteSignedOutIfLive(erasedID)
                    }
                } catch {}
            },
            { harness in
                let driver = HarnessDriver(harness: harness, adoptRaw: newRaw)
                _ = try? await AccountLifecycle.run(.signIn(account: account, tokenID: newID), on: driver)
            }
        )
        return (oldID, newID)
    }

    func runOverlappingAccountDeletedCheckAndSignIn(oldAccount: ID16, newAccount: ID16) async throws -> ID16 {
        let (oldRaw, oldID) = await signInNewSession(account: oldAccount)
        // End A's session so phone shows "Sign in again" with check credential `oldID`.
        liveSessions[oldID] = nil
        endedSessions[oldID] = .removed
        session?.invalid = true
        _ = writeSessionFile(session)
        let endedDriver = HarnessDriver(harness: self, endedToken: (oldID, oldRaw))
        try await AccountLifecycle.run(.sessionEnded(tokenID: oldID, word: .no, sessionSaved: true), on: endedDriver)
        inMemoryToken = nil

        // Now account A is deleted on the server while B is about to sign in on this phone.
        deleteAccountOnServer(oldAccount)
        ensureAccountKeyExists(for: newAccount)
        let (newID, newRaw) = makeToken()
        liveSessions[newID] = newAccount

        await runOverlapping(
            { harness in
                let driver = HarnessDriver(harness: harness)
                _ = try? await AccountLifecycle.run(.start, on: driver)
            },
            { harness in
                await harness.schedulerYield()
                let driver = HarnessDriver(harness: harness, adoptRaw: newRaw)
                _ = try? await AccountLifecycle.run(.confirmSwitch(to: newAccount, tokenID: newID), on: driver)
            }
        )
        return newID
    }

    private func noteSignedOutIfLive(_ id: ID16) {
        if liveSessions[id] != nil {
            signedOutTokens.insert(id)
        }
    }

    func assertStartFreshFails(expected: MessagesError, note: String) async {
        let sentBefore = startFreshSent.count
        let driver = HarnessDriver(harness: self)
        do {
            try await AccountLifecycle.run(.startFresh, on: driver)
            Issue.record("expected Start Fresh to fail with \(expected); \(note)")
        } catch let error as MessagesError {
            #expect(error == expected, "expected \(expected), got \(error); \(note)")
            #expect(startFreshSent.count == sentBefore, "failed Start Fresh sent tokens; \(note)")
        } catch {
            Issue.record("expected MessagesError \(expected), got \(error); \(note)")
        }
    }

    func runCleanStartAndAssert(note: String) async throws {
        faultController.clearAllFaults()
        if processDead { rebootFromDurableStorage() }
        reconcileSessionItem()
        // Mirror the app's first server contact on launch when a live session's account was
        // deleted on the server (e.g. after `.recordPendingDelete` failed and kept the session
        // file as the recoverable reference).
        if let s = session, !s.invalid, let raw = inMemoryToken, let id = AccountLifecycle.tokenID(of: raw),
           endedSessions[id] == .accountDeleted
        {
            let driver = HarnessDriver(harness: self)
            try await AccountLifecycle.run(.deleteAccount(account: s.account, askedGeneration: sessionEpoch), on: driver)
        }
        let startDriver = HarnessDriver(harness: self)
        try await AccountLifecycle.run(.start, on: startDriver)
        try assertCleanStartInvariants(note: note)
    }

    // MARK: Lifecycle state & atomic executor hooks

    func lifecycleState() -> AccountLifecycle.State {
        var unreadable: Set<AccountLifecycle.Fact> = []

        let sessionItemID: ID16?
        if sessionItemUnreadable {
            sessionItemID = nil
            unreadable.insert(.sessionItem)
        } else {
            do {
                sessionItemID = try store.read(.session).flatMap(AccountLifecycle.tokenID(of:))
            } catch {
                sessionItemID = nil
                unreadable.insert(.sessionItem)
            }
        }

        let storedSession: AccountLifecycle.State.Session? = session.map { s in
            let namesItem = !unreadable.contains(.sessionItem) && s.tokenID != nil && sessionItemID == s.tokenID
            return AccountLifecycle.State.Session(
                account: s.account,
                tokenID: s.tokenID,
                invalid: s.invalid,
                fileNamesSessionItem: namesItem
            )
        }

        let checkID: ID16?
        do {
            checkID = try vault.check().flatMap(AccountLifecycle.tokenID(of:))
        } catch {
            checkID = nil
            unreadable.insert(.check)
        }

        let vaultEntries: [ID16: ResetProofVault.Entry]
        do {
            vaultEntries = try vault.entries()
        } catch {
            vaultEntries = [:]
            unreadable.insert(.vault)
        }

        let pendingList: [ID16]
        do {
            pendingList = try readPendingListFile()
        } catch {
            pendingList = []
            unreadable.insert(.pendingList)
        }

        let pendingItems: Set<ID16>
        do {
            pendingItems = try Set(store.signOutTokenIDs())
        } catch {
            pendingItems = []
            unreadable.insert(.pendingItems)
        }

        let pendingDeletes: [ID16: AccountLifecycle.PendingDelete]
        do {
            pendingDeletes = try readPendingDeletesFile()
        } catch {
            pendingDeletes = [:]
            unreadable.insert(.pendingDeletes)
        }

        return AccountLifecycle.State(
            session: storedSession,
            sessionItemTokenID: sessionItemID,
            checkTokenID: checkID,
            vault: vaultEntries,
            pendingList: pendingList,
            pendingItems: pendingItems,
            liveTokens: liveTokens,
            pendingDeletes: pendingDeletes,
            pendingFolderErase: durablePendingFolderErase,
            localFiles: localFiles(),
            unreadable: unreadable,
            sessionEpoch: sessionEpoch,
            vaultGeneration: vaultGeneration
        )
    }

    func runLocalPrefix(
        for event: AccountLifecycle.Event,
        driver: HarnessDriver
    ) async throws -> [AccountLifecycle.PlannedStep] {
        let acquired = await enterGate()
        return try await HarnessSchedulerContext.$holdsGate.withValue(true) {
            defer { if acquired { self.leaveGate() } }
            guard !self.processDead else { return [] }
            self.reconcileSessionItem()
            if let expected = driver.expectedEpoch {
                guard self.sessionEpoch == expected else { throw MessagesError.server(code: "superseded") }
            }
            let state = self.lifecycleState()
            driver.setPlannedPendingFolderErase(
                state.unreadable.contains(.pendingFolderErase) ? nil : state.pendingFolderErase
            )
            let steps = AccountLifecycle.plan(state, event)
            let (local, rest) = AccountLifecycle.splitAtNetwork(steps)
            for planned in local {
                guard !self.processDead else { return [] }
                // Yield inside the gate under overlapping scheduling to actively test that the
                // FIFO gate blocks concurrent transitions until this local phase completes.
                await self.schedulerYield()
                guard !self.processDead else { return [] }
                do {
                    try self.performStepSync(planned.step, driver: driver)
                } catch is ModelCrashError {
                    self.processDead = true
                    return []
                } catch {
                    switch planned.policy {
                    case .abort:
                        throw error
                    case .continueAndOwe:
                        break
                    }
                }
            }
            return self.processDead ? [] : rest
        }
    }

    func runLocalSteps(
        _ steps: [AccountLifecycle.PlannedStep],
        driver: HarnessDriver
    ) async throws {
        let acquired = await enterGate()
        try await HarnessSchedulerContext.$holdsGate.withValue(true) {
            defer { if acquired { self.leaveGate() } }
            for planned in steps {
                guard !self.processDead else { return }
                await self.schedulerYield()
                guard !self.processDead else { return }
                do {
                    try self.performStepSync(planned.step, driver: driver)
                } catch is ModelCrashError {
                    self.processDead = true
                    return
                } catch {
                    switch planned.policy {
                    case .abort:
                        throw error
                    case .continueAndOwe:
                        break
                    }
                }
            }
        }
    }

    func beginStatusCheck(ids: [ID16], driver: HarnessDriver) async -> AccountLifecycle.StatusContext {
        let acquired = await enterGate()
        return await HarnessSchedulerContext.$holdsGate.withValue(true) {
            defer { if acquired { self.leaveGate() } }
            guard !self.processDead else { return AccountLifecycle.StatusContext(generation: -1, epoch: -1) }
            var tokens: [ID16: Data] = [:]
            for raw in (try? self.vault.toCheck(nowMs: self.clockMs)) ?? [] {
                if let id = AccountLifecycle.tokenID(of: raw) { tokens[id] = raw }
            }
            let check = self.session?.invalid == true ? (try? self.vault.check()).flatMap { $0 } : nil
            if let check, let id = AccountLifecycle.tokenID(of: check) { tokens[id] = check }
            for id in ids where tokens[id] == nil {
                if let raw = self.tokenBytes(for: id) { tokens[id] = raw }
            }
            let snapshot = HarnessStatusSnapshot(
                tokens: tokens,
                generation: self.vaultGeneration,
                epoch: self.sessionEpoch,
                account: self.session?.account,
                check: check
            )
            driver.setStatusSnapshot(snapshot)
            return AccountLifecycle.StatusContext(generation: snapshot.generation, epoch: snapshot.epoch)
        }
    }

    func fetchStatus(
        of id: ID16,
        context: AccountLifecycle.StatusContext,
        driver: HarnessDriver
    ) async -> AccountLifecycle.StatusReply? {
        guard !processDead, vaultGeneration == context.generation, driver.statusSnapshot().tokens[id] != nil else {
            return nil
        }
        // Network suspension point outside the lifecycle gate.
        await schedulerYield()
        guard !processDead, !faultController.shouldFailNetwork() else { return nil }
        if liveSessions[id] != nil {
            return .live
        }
        switch endedSessions[id] {
        case .proof(let account, let endedMs)?:
            return .sessionInvalid(accountDeleted: false, bareNo: false, word: .proof(account, endedMs: endedMs), reason: .replaced)
        case .cannotSay?:
            return .sessionInvalid(accountDeleted: false, bareNo: false, word: .cannotSay, reason: nil)
        case .removed?:
            return .sessionInvalid(accountDeleted: false, bareNo: false, word: .no, reason: .removed)
        case .accountDeleted?:
            return .sessionInvalid(accountDeleted: true, bareNo: false, word: .no, reason: .accountDeleted)
        case .expired?, nil:
            return .sessionInvalid(accountDeleted: false, bareNo: true, word: .no, reason: nil)
        }
    }

    func finishStatusCheck(
        id: ID16,
        reply: AccountLifecycle.StatusReply,
        context: AccountLifecycle.StatusContext,
        driver: HarnessDriver
    ) async -> Bool {
        let acquired = await enterGate()
        return await HarnessSchedulerContext.$holdsGate.withValue(true) {
            defer { if acquired { self.leaveGate() } }
            guard !self.processDead, self.vaultGeneration == context.generation else { return false }
            let snapshot = driver.statusSnapshot()
            guard let raw = snapshot.tokens[id] else { return false }
            let isActiveCheck = raw == snapshot.check
                && self.sessionEpoch == context.epoch
                && self.session?.account == snapshot.account
                && self.session?.invalid == true
                && (try? self.vault.check()).flatMap({ $0 }) == snapshot.check
            let word = AccountLifecycle.resolveStatusWord(from: reply, isActiveCheck: isActiveCheck)
            let state = self.lifecycleState()
            driver.setPlannedPendingFolderErase(
                state.unreadable.contains(.pendingFolderErase) ? nil : state.pendingFolderErase
            )
            return AccountLifecycle.runAnsweredSync(
                id: id,
                word: word,
                state: state,
                noteLiveToken: { self.liveTokens.insert($0) },
                clearLiveToken: { self.liveTokens.remove($0) },
                perform: {
                    guard !self.processDead else { throw ModelCrashError.crashed }
                    try self.performStepSync($0, driver: driver)
                },
                onContinueError: { _, error in
                    if error is ModelCrashError { self.processDead = true }
                }
            )
        }
    }

    func prepareSignOutOnServer(_ id: ID16, driver: HarnessDriver) async throws -> AccountLifecycle.SignOutTicket? {
        let acquired = await enterGate()
        return try await HarnessSchedulerContext.$holdsGate.withValue(true) {
            defer { if acquired { self.leaveGate() } }
            guard !self.processDead else { return nil }
            guard !self.signingOutIDs.contains(id) else { return nil }
            let raw = try self.store.read(.signOutToken(id))
            if raw == nil {
                guard try self.readPendingListFile().contains(id) else { return nil }
            }
            self.signingOutIDs.insert(id)
            if let raw { driver.setSignOutRaw(raw, for: id) }
            return AccountLifecycle.SignOutTicket(id: id, generation: self.vaultGeneration)
        }
    }

    func performSignOutOnServer(
        _ ticket: AccountLifecycle.SignOutTicket,
        driver: HarnessDriver
    ) async -> AccountLifecycle.SignOutConfirmation? {
        guard !processDead else { return nil }
        guard driver.signOutRaw(for: ticket.id) != nil else {
            return AccountLifecycle.SignOutConfirmation(word: nil)
        }
        // Network suspension point outside the lifecycle gate.
        await schedulerYield()
        guard !processDead, !faultController.shouldFailNetwork() else { return nil }
        // Mirror `finishSignOut`: `DELETE /devices/me/push` returns 401 when already ended, so
        // `POST /auth/sign-out` is only called while the session is live on the server.
        if liveSessions[ticket.id] == nil {
            let word: ResetProofVault.Word = switch endedSessions[ticket.id] {
            case .proof(let account, let endedMs)?: .proof(account, endedMs: endedMs)
            case .cannotSay?: .cannotSay
            default: .no
            }
            return AccountLifecycle.SignOutConfirmation(word: word)
        }
        liveSessions[ticket.id] = nil
        signOutCounts[ticket.id, default: 0] += 1
        return AccountLifecycle.SignOutConfirmation(word: .cannotSay)
    }

    func finishSignOutOnServer(
        ticket: AccountLifecycle.SignOutTicket,
        confirmation: AccountLifecycle.SignOutConfirmation?,
        driver: HarnessDriver
    ) async {
        let acquired = await enterGate()
        await HarnessSchedulerContext.$holdsGate.withValue(true) {
            defer { if acquired { self.leaveGate() } }
            guard !self.processDead else { return }
            guard let confirmation else {
                self.signingOutIDs.remove(ticket.id)
                return
            }
            let effectiveWord = self.vaultGeneration == ticket.generation ? confirmation.word : nil
            let state = self.lifecycleState()
            driver.setPlannedPendingFolderErase(
                state.unreadable.contains(.pendingFolderErase) ? nil : state.pendingFolderErase
            )
            AccountLifecycle.runSignOutConfirmedSync(
                id: ticket.id,
                word: effectiveWord,
                state: state,
                clearLiveToken: { self.liveTokens.remove($0) },
                cancelSignOutInFlight: { self.signingOutIDs.remove($0) },
                perform: {
                    guard !self.processDead else { throw ModelCrashError.crashed }
                    try self.performStepSync($0, driver: driver)
                },
                onContinueError: { _, error in
                    if error is ModelCrashError { self.processDead = true }
                }
            )
        }
    }

    private func performStepSync(_ step: AccountLifecycle.Step, driver: HarnessDriver) throws {
        guard !processDead else { throw ModelCrashError.crashed }
        switch step {
        case .fail(.unreadableState):
            throw MessagesError.server(code: "keychain")

        case .sweep(let ending):
            let live = !ending && session.map { !$0.invalid } == true
            try vault.sweep(holder: { self.holder(for: $0) }, liveSession: live, nowMs: clockMs)

        case .ensureHeld(let id):
            guard try vault.holds(id: id) else { throw SecretStoreError.notKept }

        case .deleteInvalidSession(let id, let expectedEpoch, let requireHeld, let requireCheck):
            guard sessionEpoch == expectedEpoch, session == nil || session?.invalid == true else {
                throw AccountLifecycle.StaleError.sessionChanged
            }
            guard let raw = try store.read(.session), AccountLifecycle.tokenID(of: raw) == id else { return }
            if requireHeld { try vault.ensureHeld(raw) }
            if requireCheck {
                guard let checkRaw = try vault.check(), AccountLifecycle.tokenID(of: checkRaw) == id else {
                    throw SecretStoreError.notKept
                }
            }
            try store.delete(.session)

        case .scopePendingDeletes:
            var current = try readPendingDeletesFile()
            var changed = false
            for account in current.keys where current[account]?.scope == .wholeVault {
                current[account]?.scope = .accountOnly
                changed = true
            }
            if changed { try writePendingDeletesFile(current) }

        case .recordPendingDelete(let account, let scope, let localErased, let expectedEpoch):
            if let expectedEpoch {
                guard sessionEpoch == expectedEpoch, session?.account == account else {
                    throw AccountLifecycle.StaleError.sessionChanged
                }
            }
            var current = try readPendingDeletesFile()
            if var existing = current[account] {
                if scope == .wholeVault { existing.scope = .wholeVault }
                if !localErased || expectedEpoch != nil {
                    existing.localErased = false
                }
                current[account] = existing
            } else {
                let verifiedLocalErased: Bool
                if localErased, expectedEpoch == nil {
                    let markerPresent = driver.plannedPendingFolderErase() == true
                    if scope == .accountOnly, session != nil, !markerPresent {
                        verifiedLocalErased = true
                    } else {
                        let storedSession: AccountLifecycle.State.Session? = session.map {
                            .init(account: $0.account, tokenID: $0.tokenID, invalid: $0.invalid, fileNamesSessionItem: false)
                        }
                        let checkState = AccountLifecycle.State(
                            session: storedSession,
                            pendingDeletes: current,
                            localFiles: localFiles()
                        )
                        verifiedLocalErased = AccountLifecycle.isLocallyErased(
                            for: account,
                            record: AccountLifecycle.PendingDelete(scope: scope, localErased: false, secretsDeleted: false),
                            in: checkState
                        )
                    }
                } else {
                    verifiedLocalErased = false
                }
                current[account] = AccountLifecycle.PendingDelete(
                    scope: scope,
                    localErased: verifiedLocalErased,
                    secretsDeleted: false
                )
            }
            try writePendingDeletesFile(current)
            if faultController.checkCrash(after: .afterRecordPendingDelete) {
                processDead = true
                throw ModelCrashError.crashed
            }

        case .confirmLocalErased(let account):
            var deletes = try readPendingDeletesFile()
            guard var record = deletes[account] else { return }
            let storedSession: AccountLifecycle.State.Session? = session.map {
                .init(account: $0.account, tokenID: $0.tokenID, invalid: $0.invalid, fileNamesSessionItem: false)
            }
            let state = AccountLifecycle.State(
                session: storedSession,
                pendingDeletes: deletes,
                localFiles: localFiles()
            )
            guard AccountLifecycle.isLocallyErased(for: account, record: record, in: state) else { return }
            record.localErased = true
            if record.isComplete {
                deletes.removeValue(forKey: account)
            } else {
                deletes[account] = record
            }
            try writePendingDeletesFile(deletes)

        case .checkJoinedKeyNotes, .revokeJoinedKey:
            break

        case .writeSession(let account, let tokenID, let expectedEpoch):
            guard sessionEpoch == expectedEpoch else { throw AccountLifecycle.StaleError.sessionChanged }
            guard let raw = driver.adoptRaw else { return }
            try store.write(.session, raw)
            sessionEpoch += 1
            sessionItemUnreadable = false
            inMemoryToken = raw
            let next = DurableSession(account: account, tokenID: tokenID, invalid: false)
            session = next
            durableStoreFilesPresent = true
            _ = writeSessionFile(next)
            // Oracle (I1): another account's session has now been written, so other accounts'
            // proofs may legitimately be forgotten.
            for other in trackedProofs.keys where other != account {
                trackedProofs[other] = nil
            }
            if faultController.checkCrash() {
                processDead = true
                throw ModelCrashError.crashed
            }

        case .keepCheck(let id, let expectedEpoch):
            guard sessionEpoch == expectedEpoch else { throw AccountLifecycle.StaleError.sessionChanged }
            guard let raw = driver.rawToken(for: id) ?? tokenBytes(for: id) else { throw SecretStoreError.notKept }
            try vault.keepCheck(raw)

        case .releaseCheck(let expectedTokenID, let expectedEpoch):
            guard sessionEpoch == expectedEpoch else { throw AccountLifecycle.StaleError.sessionChanged }
            guard let raw = try vault.check(), AccountLifecycle.tokenID(of: raw) == expectedTokenID else { return }
            try vault.releaseCheck()

        case .dropCheck(let expectedTokenID, let expectedEpoch):
            guard sessionEpoch == expectedEpoch else { throw AccountLifecycle.StaleError.sessionChanged }
            guard let raw = try vault.check(), AccountLifecycle.tokenID(of: raw) == expectedTokenID else { return }
            try vault.dropCheck()

        case .forget(let account, let expectedEpoch):
            guard sessionEpoch == expectedEpoch, let s = session, !s.invalid, s.account == account else {
                throw AccountLifecycle.StaleError.sessionChanged
            }
            let pendingItems = try Set(store.signOutTokenIDs())
            let entries = try vault.entries()
            let hasUnkeptLive = liveTokens.contains { id in
                guard !pendingItems.contains(id), let entry = entries[id] else { return false }
                return entry.account != account && entry.account != ResetProofVault.unknownAccount
            }
            if hasUnkeptLive { throw SecretStoreError.notKept }
            do {
                if try vault.forget(except: account) > 0 { vaultGeneration += 1 }
            } catch {
                vaultGeneration += 1
                throw error
            }

        case .keepPending(let id):
            guard let raw = tokenBytes(for: id) else { throw SecretStoreError.notKept }
            do {
                try store.write(.signOutToken(id), raw)
            } catch {
                liveTokens.insert(id)
                throw error
            }
            do {
                var ids = try readPendingListFile()
                if !ids.contains(id) {
                    ids.append(id)
                    try writePendingListFile(ids)
                }
            } catch {}
            if faultController.checkCrash(after: .afterKeepPending) {
                processDead = true
                throw ModelCrashError.crashed
            }

        case .listOrphan(let id):
            var ids = try readPendingListFile()
            if !ids.contains(id) {
                ids.append(id)
                try writePendingListFile(ids)
            }

        case .recordAnswer(let id, let word, let expectedGeneration):
            guard vaultGeneration == expectedGeneration else {
                throw AccountLifecycle.StaleError.vaultGenerationChanged
            }
            guard let raw = driver.rawToken(for: id) ?? tokenBytes(for: id) else { return }
            try vault.record(raw, .answered(word, holder(for: raw)), nowMs: clockMs)

        case .dropPending(let id):
            defer { signingOutIDs.remove(id) }
            var firstError: (any Error)?
            do { try store.delete(.signOutToken(id)) } catch { firstError = error }
            do {
                let remaining = try readPendingListFile().filter { $0 != id }
                try writePendingListFile(remaining)
            } catch {
                if firstError == nil { firstError = error }
            }
            liveTokens.remove(id)
            if let firstError { throw firstError }

        case .revalidateErase(let expected):
            try revalidateErase(expected, deleteAccountKey: false, checkSessionItem: true)

        case .erase(let deleteAccountKey, let expected, let checkSessionItem, let pendingDeleteAccounts):
            try revalidateErase(expected, deleteAccountKey: deleteAccountKey, checkSessionItem: checkSessionItem)
            if session != nil || localFiles().anyPresent {
                durablePendingFolderErase = true
            }
            let wasLiveToken: ID16? = if !deleteAccountKey, let s = session, !s.invalid {
                expected.sessionItemTokenID ?? s.tokenID
            } else {
                nil
            }
            sessionEpoch += 1
            sessionItemUnreadable = false
            let erasingAccount = session?.account
            if deleteAccountKey, let account = erasingAccount {
                vaultGeneration += 1
                liveTokens.removeAll()
                deletedAccounts.insert(account)
                trackedProofs[account] = nil
            } else if !deleteAccountKey {
                try? store.deleteDeviceItems()
            }
            session = nil
            inMemoryToken = nil
            let sessionRemoved = writeSessionFile(nil)
            if sessionRemoved { durableStoreFilesPresent = false }
            if let wasLiveToken { driver.noteErasedLiveToken(wasLiveToken) }
            if faultController.checkCrash(after: .afterErase) {
                processDead = true
                throw ModelCrashError.crashed
            }
            guard sessionRemoved, !localFiles().anyPresent else {
                throw ModelFaultError.sessionFileWrite
            }
            if !pendingDeleteAccounts.isEmpty {
                var deletes = try readPendingDeletesFile()
                var changed = false
                for account in pendingDeleteAccounts {
                    guard var record = deletes[account] else { continue }
                    record.localErased = true
                    if record.isComplete {
                        deletes.removeValue(forKey: account)
                    } else {
                        deletes[account] = record
                    }
                    changed = true
                }
                if changed { try writePendingDeletesFile(deletes) }
            }
            durablePendingFolderErase = false

        case .deleteEverything(let account, let scope):
            let effectiveScope: AccountLifecycle.DeletionScope =
                (scope == .wholeVault && (session == nil || session?.account == account))
                ? .wholeVault
                : .accountOnly
            var firstError: (any Error)?
            func attempt(_ body: () throws -> Void) {
                do { try body() } catch { if firstError == nil { firstError = error } }
            }
            switch effectiveScope {
            case .wholeVault:
                vaultGeneration += 1
                attempt { try store.deleteEverything(account: account, wholeVault: true) }
                attempt { try vault.dropCheck() }
            case .accountOnly:
                attempt { try store.deleteEverything(account: account, wholeVault: false) }
            }
            if let firstError { throw firstError }
            var remaining = try readPendingDeletesFile()
            if var record = remaining[account] {
                record.secretsDeleted = true
                if record.isComplete {
                    remaining.removeValue(forKey: account)
                } else {
                    remaining[account] = record
                }
                try writePendingDeletesFile(remaining)
            }

        case .readStartFreshTokens(let account):
            if let check = driver.startFreshCheck {
                let currentID = inMemoryToken.flatMap(AccountLifecycle.tokenID(of:))
                guard sessionEpoch == check.epoch, currentID == check.tokenID, session != nil else {
                    throw MessagesError.notSignedIn
                }
            }
            let candidates: (proofs: [Data], toAsk: [Data])
            do {
                candidates = try vault.startFreshCandidates(account, nowMs: clockMs)
            } catch {
                throw MessagesError.server(code: "keychain")
            }
            if Set(candidates.proofs).union(candidates.toAsk).count > ResetProofName.sendLimit {
                throw MessagesError.offline
            }
            let read: [Data]
            do {
                read = try vault.startFreshTokens(account, nowMs: clockMs)
            } catch {
                throw MessagesError.server(code: "keychain")
            }
            let proofIDsNow: Set<ID16> = faultController.withoutFaults {
                let names = (try? store.resetProofNames()) ?? []
                return Set(names.filter { $0.kind == .proof && $0.account == account }.map(\.id))
            }
            driver.setStartFreshTokens(read, proofIDsAtRead: proofIDsNow)

        case .askStatus, .signOutOnServer:
            break
        }
    }

    private func revalidateErase(
        _ expected: AccountLifecycle.EraseExpectation,
        deleteAccountKey: Bool,
        checkSessionItem: Bool = true
    ) throws {
        guard sessionEpoch == expected.sessionEpoch else {
            throw AccountLifecycle.StaleError.sessionChanged
        }
        guard session?.account == expected.account, session?.tokenID == expected.sessionFileTokenID else {
            throw AccountLifecycle.StaleError.sessionChanged
        }
        guard checkSessionItem else { return }
        if deleteAccountKey {
            if let currentItemID = (try? store.read(.session)).flatMap({ $0 }).flatMap(AccountLifecycle.tokenID(of:)) {
                if currentItemID != expected.sessionItemTokenID
                    && (expected.sessionFileTokenID == nil || currentItemID != expected.sessionFileTokenID)
                {
                    throw AccountLifecycle.StaleError.sessionChanged
                }
            }
        } else {
            let currentItemID = try store.read(.session).flatMap(AccountLifecycle.tokenID(of:))
            if let currentItemID, currentItemID != expected.sessionItemTokenID {
                throw AccountLifecycle.StaleError.sessionChanged
            }
        }
    }

    // MARK: Driver loop and invariants I1-I4

    func runSequence(seed: Int, steps: Int) async throws {
        var history: [String] = []
        for stepIndex in 0..<steps {
            clockMs += 1 + rng.next() % 50
            let faultyStep = rng.next() % 100 >= 30
            faultController.setRandomEnabled(faultyStep, ratePercent: 10 + rng.next() % 15)
            // Occasionally arm a random mid-operation crash.
            if faultyStep, rng.next() % 7 == 0 {
                faultController.setCrashCountdown(Int(1 + rng.next() % 4))
            } else {
                faultController.setCrashCountdown(nil)
            }

            let op = Int(rng.next() % 14)
            var label = ""
            switch op {
            case 0, 1:
                let account: ID16?
                if let current = session?.account {
                    account = activeAccounts.contains(current) ? current : nil
                } else {
                    account = activeAccounts[Int(rng.next() % UInt64(activeAccounts.count))]
                }
                if let account {
                    ensureAccountKeyExists(for: account)
                    let (id, raw) = makeToken()
                    liveSessions[id] = account
                    let driver = HarnessDriver(harness: self, adoptRaw: raw)
                    label = "signIn(\(account.hex.prefix(4)))"
                    try? await AccountLifecycle.run(.signIn(account: account, tokenID: id), on: driver)
                } else {
                    label = "start(deletedSessionWaiting)"
                    let driver = HarnessDriver(harness: self)
                    try? await AccountLifecycle.run(.start, on: driver)
                }

            case 2:
                // Account switch to the other active account (only after ending any live old session,
                // mirroring "Sign in again" -> switch).
                let other = activeAccounts.first { $0 != session?.account } ?? activeAccounts[0]
                if let cur = session, cur.account != other, !cur.invalid,
                   let curID = currentSessionTokenID(), liveSessions[curID] == cur.account
                {
                    liveSessions[curID] = nil
                    endedSessions[curID] = .expired
                }
                ensureAccountKeyExists(for: other)
                let (id, raw) = makeToken()
                liveSessions[id] = other
                let driver = HarnessDriver(harness: self, adoptRaw: raw)
                label = "confirmSwitch(\(other.hex.prefix(4)))"
                try? await AccountLifecycle.run(.confirmSwitch(to: other, tokenID: id), on: driver)

            case 3:
                label = "signOut"
                let epoch = sessionEpoch
                let driver = HarnessDriver(harness: self, expectedEpoch: epoch)
                do {
                    try await AccountLifecycle.run(.signOut, on: driver)
                    if let erasedID = driver.erasedLiveTokenID(), liveSessions[erasedID] != nil {
                        signedOutTokens.insert(erasedID)
                    }
                } catch {}
                if !processDead, !durablePendingList.isEmpty, rng.next() % 2 == 0 {
                    let retryDriver = HarnessDriver(harness: self)
                    try? await AccountLifecycle.run(.retryPending, on: retryDriver)
                }

            case 4:
                label = "remoteReplace"
                try await simulateRemoteStartFresh(hearImmediately: rng.next() % 2 == 0)

            case 5:
                label = "startFresh"
                try await simulateStartFresh(seed: seed, step: stepIndex, history: history)

            case 6:
                if let s = session, !s.invalid,
                   let raw = inMemoryToken, let sid = AccountLifecycle.tokenID(of: raw),
                   liveSessions[sid] == s.account
                {
                    let account = s.account
                    let askedGeneration = sessionEpoch
                    label = "deleteAccount(\(account.hex.prefix(4)))"
                    deleteAccountOnServer(account)
                    let driver = HarnessDriver(harness: self)
                    try? await AccountLifecycle.run(.deleteAccount(account: account, askedGeneration: askedGeneration), on: driver)
                    replaceDeletedAccount(account)
                } else {
                    label = "start(noAccountToDelete)"
                    let driver = HarnessDriver(harness: self)
                    try? await AccountLifecycle.run(.start, on: driver)
                }

            case 7:
                label = "start"
                let driver = HarnessDriver(harness: self)
                try? await AccountLifecycle.run(.start, on: driver)

            case 8:
                label = "retryPending"
                let driver = HarnessDriver(harness: self)
                try? await AccountLifecycle.run(.retryPending, on: driver)

            case 9:
                label = "serverExpire"
                expireOneProofOnServer()

            case 10:
                label = "overflowStartFresh"
                injectOverflowCandidates()
                try await simulateStartFresh(seed: seed, step: stepIndex, history: history)

            case 11:
                // Explicit crash & reboot from durable storage (drops all volatile state).
                label = "crashReboot"
                rebootFromDurableStorage()

            case 12:
                // Deterministic overlapping pair of concurrent lifecycle transitions.
                label = try await runRandomOverlappingPair(seed: seed, step: stepIndex, history: history)

            default:
                // Local erase (`.endLocal`) on an ended session, else `.start`.
                if let s = session, s.invalid {
                    label = "endLocal"
                    let driver = HarnessDriver(harness: self)
                    try? await AccountLifecycle.run(.endLocal, on: driver)
                } else {
                    label = "start"
                    let driver = HarnessDriver(harness: self)
                    try? await AccountLifecycle.run(.start, on: driver)
                }
            }

            if processDead {
                label += "+CRASH"
                faultController.setCrashCountdown(nil)
                rebootFromDurableStorage()
            }

            history.append("\(stepIndex):\(label)[faulty=\(faultyStep)]")
            try assertStepInvariants(note: "seed \(seed) after \(history.last!)")

            if (stepIndex + 1) % 6 == 0 {
                try await runCleanStartAndAssert(
                    note: "seed \(seed) cleanStart at step \(stepIndex); \(history.suffix(8).joined(separator: " -> "))"
                )
                history.append("\(stepIndex):cleanStart")
            }
        }

        try await runCleanStartAndAssert(
            note: "seed \(seed) final cleanStart; \(history.suffix(10).joined(separator: " -> "))"
        )
    }

    private func runRandomOverlappingPair(seed: Int, step: Int, history: [String]) async throws -> String {
        let kind = Int(rng.next() % 3)
        switch kind {
        case 0:
            // Sign Out interleaved with Sign In (same account).
            let account: ID16
            if let current = session?.account, activeAccounts.contains(current) {
                account = current
            } else if session == nil {
                account = activeAccounts[0]
                _ = await signInNewSession(account: account)
            } else {
                let driver = HarnessDriver(harness: self)
                _ = try? await AccountLifecycle.run(.start, on: driver)
                return "overlap(skippedDeleted)"
            }
            let signOutEpoch = sessionEpoch
            ensureAccountKeyExists(for: account)
            let (newID, newRaw) = makeToken()
            liveSessions[newID] = account
            await runOverlapping(
                { harness in
                    await harness.schedulerYield()
                    let driver = HarnessDriver(harness: harness, expectedEpoch: signOutEpoch)
                    do {
                        try await AccountLifecycle.run(.signOut, on: driver)
                        if let erasedID = driver.erasedLiveTokenID() {
                            await harness.noteSignedOutIfLive(erasedID)
                        }
                    } catch {}
                },
                { harness in
                    let driver = HarnessDriver(harness: harness, adoptRaw: newRaw)
                    _ = try? await AccountLifecycle.run(.signIn(account: account, tokenID: newID), on: driver)
                }
            )
            return "overlap(signOut+signIn)"

        case 1:
            // Start check interleaved with Sign In.
            let account: ID16
            if let current = session?.account {
                guard activeAccounts.contains(current) else {
                    let driver = HarnessDriver(harness: self)
                    _ = try? await AccountLifecycle.run(.start, on: driver)
                    return "overlap(skippedDeleted)"
                }
                account = current
            } else {
                account = activeAccounts[Int(rng.next() % UInt64(activeAccounts.count))]
            }
            ensureAccountKeyExists(for: account)
            let (newID, newRaw) = makeToken()
            liveSessions[newID] = account
            await runOverlapping(
                { harness in
                    let driver = HarnessDriver(harness: harness)
                    _ = try? await AccountLifecycle.run(.start, on: driver)
                },
                { harness in
                    await harness.schedulerYield()
                    let driver = HarnessDriver(harness: harness, adoptRaw: newRaw)
                    _ = try? await AccountLifecycle.run(.signIn(account: account, tokenID: newID), on: driver)
                }
            )
            return "overlap(start+signIn)"

        default:
            // Start Fresh (with overflow if signed in) interleaved with Start check.
            if session != nil, session?.invalid == false {
                injectOverflowCandidates()
            }
            await runOverlapping(
                { harness in
                    try? await harness.simulateStartFresh(seed: seed, step: step, history: history)
                },
                { harness in
                    await harness.schedulerYield()
                    let driver = HarnessDriver(harness: harness)
                    _ = try? await AccountLifecycle.run(.start, on: driver)
                }
            )
            return "overlap(startFresh+start)"
        }
    }

    func simulateRemoteStartFresh(hearImmediately: Bool) async throws {
        guard let s = session, !s.invalid else { return }
        let raw = faultController.withoutFaults { (try? store.read(.session)).flatMap { $0 } }
        guard let raw, let id = AccountLifecycle.tokenID(of: raw), liveSessions[id] == s.account else { return }
        let endedMs = nextServerMs()
        liveSessions[id] = nil
        endedSessions[id] = .proof(account: s.account, endedMs: endedMs)
        currentRunProof[s.account] = id
        proofEndedMs[id] = endedMs
        trackedProofs[s.account, default: []].insert(id)

        if hearImmediately {
            let word: ResetProofVault.Word = rng.next() % 3 == 0 ? .cannotSay : .proof(s.account, endedMs: endedMs)
            session?.invalid = true
            let saved = writeSessionFile(session)
            let driver = HarnessDriver(harness: self, endedToken: (id, raw))
            try? await AccountLifecycle.run(
                .sessionEnded(tokenID: id, word: word, sessionSaved: saved),
                on: driver
            )
            inMemoryToken = nil
        }
    }

    func injectOverflowCandidates() {
        guard let s = session, !s.invalid else { return }
        faultController.withoutFaults {
            let existing = (try? store.resetProofNames()) ?? []
            let entries = AccountLifecycle.vaultEntries(from: existing)
            let currentCount = entries.values.filter {
                ($0.kind == .proof && $0.account == s.account)
                    || ($0.kind == .toAsk && ($0.account == s.account || $0.account == ResetProofVault.unknownAccount))
            }.count
            let needed = max(0, ResetProofName.sendLimit + 2 - currentCount)
            guard needed > 0 else { return }
            let makeNewCurrent = currentRunProof[s.account] == nil || rng.next() % 2 == 0
            for i in 0..<needed {
                let (id, raw) = makeToken()
                if makeNewCurrent && i == 0 {
                    let ms = nextServerMs()
                    endedSessions[id] = .proof(account: s.account, endedMs: ms)
                    currentRunProof[s.account] = id
                    proofEndedMs[id] = ms
                    trackedProofs[s.account, default: []].insert(id)
                } else {
                    endedSessions[id] = .expired
                }
                let acct = i % 3 == 0 ? ResetProofVault.unknownAccount : s.account
                try? vault.record(raw, .unknown(acct), nowMs: clockMs)
                clockMs += 1
            }
        }
    }

    /// Independent I4 oracle: determines from the model server's proof record and raw durable
    /// Keychain places (never from `startFreshCandidates` or `startFreshTokens`) whether the phone
    /// holds `account`'s current run's token.
    private func independentOracleHoldsCurrentRunProof(for account: ID16) -> ID16? {
        guard let current = currentRunProof[account],
              case .proof(let owner, _) = endedSessions[current],
              owner == account,
              let expectedRaw = rawByID[current]
        else { return nil }

        let held: Bool = faultController.withoutFaults {
            if let raw = (try? store.read(.endedSession)).flatMap({ $0 }), raw == expectedRaw {
                return true
            }
            if let raw = (try? store.read(.signOutToken(current))).flatMap({ $0 }), raw == expectedRaw {
                return true
            }
            let names = ((try? store.resetProofNames()) ?? []).filter { $0.id == current }
            for name in names {
                let accountMatches = name.account == account
                    || (name.kind == .toAsk && name.account == ResetProofVault.unknownAccount)
                if accountMatches, (try? store.read(.resetProof(name))) == expectedRaw {
                    return true
                }
            }
            return false
        }
        return held ? current : nil
    }

    private func simulateStartFresh(seed: Int, step: Int, history: [String]) async throws {
        // Start Fresh can only be sent from a live session that is still live on the server.
        guard let s = session, !s.invalid,
              let sid = inMemoryToken.flatMap(AccountLifecycle.tokenID(of:)),
              liveSessions[sid] == s.account
        else { return }
        let account = s.account
        let epoch = sessionEpoch
        let expectedCurrent = independentOracleHoldsCurrentRunProof(for: account)
        let sentBefore = startFreshSent.count
        faultController.resetKeychainReadFailureFlag()
        let driver = HarnessDriver(harness: self, startFreshCheck: (epoch: epoch, tokenID: sid))
        do {
            try await AccountLifecycle.run(.startFresh, on: driver)
            if processDead { return }
            guard let tokens = driver.startFreshTokens() else {
                // Only valid if a concurrent transition ended or replaced the session before planning.
                #expect(
                    session == nil || session?.invalid == true || sessionEpoch != epoch,
                    "Start Fresh returned without reading tokens while session remained current; seed \(seed) step \(step)"
                )
                return
            }
            let sentIDs = tokens.compactMap(AccountLifecycle.tokenID(of:))
            startFreshSent.append((account: account, tokens: sentIDs))
            #expect(sentIDs.count <= ResetProofName.sendLimit, "I4 sendLimit exceeded; seed \(seed) step \(step)")
            if let expectedCurrent, currentRunProof[account] == expectedCurrent {
                #expect(
                    sentIDs.contains(expectedCurrent),
                    "I4 current run's token omitted; seed \(seed) step \(step) \(history.suffix(6))"
                )
                if driver.startFreshProofIDsAtRead().contains(expectedCurrent) {
                    #expect(sentIDs.first == expectedCurrent, "I4 current run's proof was not first; seed \(seed) step \(step)")
                }
            }
        } catch let error as MessagesError {
            // I4: failed Start Fresh sends nothing; unresolved overflow fails with `.offline`
            // and an unreadable Keychain fails with `.server(code: "keychain")`.
            #expect(startFreshSent.count == sentBefore, "I4 failed Start Fresh still sent; seed \(seed) step \(step)")
            if error == .notSignedIn { return }
            if !faultController.sawKeychainReadFailure {
                #expect(error == .offline, "I4 expected .offline on unresolved overflow, got \(error); seed \(seed) step \(step)")
            } else {
                #expect(
                    error == .offline || error == .server(code: "keychain"),
                    "I4 unexpected error \(error); seed \(seed) step \(step)"
                )
            }
        }
    }

    private func deleteAccountOnServer(_ account: ID16) {
        for (id, owner) in liveSessions where owner == account {
            liveSessions[id] = nil
            endedSessions[id] = .accountDeleted
        }
        for (id, ended) in endedSessions {
            if case .proof(let owner, _) = ended, owner == account {
                endedSessions[id] = .accountDeleted
            }
        }
        currentRunProof[account] = nil
        trackedProofs[account] = nil
    }

    private func replaceDeletedAccount(_ deleted: ID16) {
        if let idx = activeAccounts.firstIndex(of: deleted) {
            activeAccounts[idx] = rng.nextID16()
        }
    }

    private func expireOneProofOnServer() {
        let candidates = endedSessions.compactMap { id, ended -> (ID16, ID16)? in
            if case .proof(let account, _) = ended { return (id, account) }
            return nil
        }.sorted { $0.0.hex < $1.0.hex }
        guard !candidates.isEmpty else { return }
        let (id, account) = candidates[Int(rng.next() % UInt64(candidates.count))]
        endedSessions[id] = .expired
        trackedProofs[account]?.remove(id)
        if currentRunProof[account] == id {
            let remaining = endedSessions.compactMap { tokenID, ended -> (ID16, UInt64)? in
                if case .proof(let owner, let ms) = ended, owner == account { return (tokenID, ms) }
                return nil
            }
            currentRunProof[account] = remaining.max { $0.1 < $1.1 }?.0
        }
    }

    // MARK: Invariant assertions

    private func phoneHolds(_ id: ID16) throws -> Bool {
        try faultController.withoutFaults {
            if let raw = try store.read(.session), AccountLifecycle.tokenID(of: raw) == id { return true }
            if let raw = try store.read(.endedSession), AccountLifecycle.tokenID(of: raw) == id { return true }
            if try store.signOutTokenIDs().contains(id) { return true }
            if try store.resetProofNames().contains(where: { $0.id == id }) { return true }
            return false
        }
    }

    private func assertStepInvariants(note: String) throws {
        // I1: a proof token is never lost except by the server's no, the room of 8 by server time,
        // Delete Account of ITS account, or another account's session being written.
        let vaultNames = try faultController.withoutFaults { try store.resetProofNames() }
        let vaultEntries = AccountLifecycle.vaultEntries(from: vaultNames)
        for (account, ids) in trackedProofs {
            let proofsOfAccount = vaultEntries.compactMap { id, entry -> UInt64? in
                guard entry.kind == .proof, entry.account == account else { return nil }
                return proofEndedMs[id]
            }
            for id in ids {
                if try phoneHolds(id) { continue }
                let ms = proofEndedMs[id] ?? 0
                let newerInRoom = proofsOfAccount.filter { $0 > ms }.count
                if newerInRoom >= ResetProofName.limit {
                    trackedProofs[account]?.remove(id)
                    continue
                }
                Issue.record("I1 proof \(id.hex.prefix(6)) of \(account.hex.prefix(6)) lost; newerInRoom=\(newerInRoom); \(note)")
            }
        }

        // I2 (every step): the server heard each sign-out at most once per token.
        for (id, count) in signOutCounts {
            #expect(count <= 1, "I2 sign-out heard \(count) times for \(id.hex.prefix(6)); \(note)")
        }
    }

    private func assertCleanStartInvariants(note: String) throws {
        try assertStepInvariants(note: note)

        // I2 (after fault-free `.start` with network): no signed-out token remains live on server.
        for id in signedOutTokens {
            #expect(liveSessions[id] == nil, "I2 signed-out token \(id.hex.prefix(6)) still live on server; \(note)")
        }
        for (id, count) in signOutCounts {
            #expect(count <= 1, "I2 sign-out heard \(count) times for \(id.hex.prefix(6)); \(note)")
        }

        // I3: one fault-free `.start` reaches the clean state.
        try faultController.withoutFaults {
            // 1. No check credential with a valid session (or when signed out).
            if session == nil || session?.invalid == false {
                #expect(try store.read(.endedSession) == nil, "I3 leftover check credential; \(note)")
            }
            // 2. No leftover `.session` item when signed out or invalid.
            if session == nil || session?.invalid == true {
                #expect(try store.read(.session) == nil, "I3 leftover .session item; \(note)")
            }
            // 3. No other account's entries once another account's session is written.
            if let s = session, !s.invalid {
                let itemID = try store.read(.session).flatMap(AccountLifecycle.tokenID(of:))
                if s.tokenID != nil, itemID == s.tokenID {
                    let foreign = try store.resetProofNames().filter {
                        $0.account != s.account && $0.account != ResetProofVault.unknownAccount
                    }
                    #expect(foreign.isEmpty, "I3 other account's vault entries remain: \(foreign); \(note)")
                }
            }
            // 4. No pending deletes, folder erases, or account keys/vault entries left for deleted accounts.
            #expect(durablePendingDeletes.isEmpty, "I3 pendingDeletes not cleared; \(note)")
            #expect(!durablePendingFolderErase, "I3 pendingFolderErase not cleared; \(note)")
            for account in deletedAccounts {
                #expect(try store.read(.accountKey(account)) == nil, "I3 accountKey remained after Delete Account; \(note)")
                #expect(try store.syncedAccountKeyIDs(account).isEmpty, "I3 syncedAccountKey remained after Delete Account; \(note)")
                #expect(try !store.localAccountKeyAccounts().contains(account), "I3 localAccountKey remained after Delete Account; \(note)")
                #expect(try store.keptAccountKeyIDs(account).isEmpty, "I3 keptAccountKey remained after Delete Account; \(note)")
                #expect(try store.read(.pendingAccountKey(account)) == nil, "I3 pendingAccountKey remained after Delete Account; \(note)")
                let deletedVault = try store.resetProofNames().filter { $0.account == account }
                #expect(deletedVault.isEmpty, "I3 deleted account's vault entries remained: \(deletedVault); \(note)")
            }
            // 5. No orphan pending item (and with network up, no pending sign-outs left at all).
            let items = try Set(store.signOutTokenIDs())
            let orphans = items.subtracting(durablePendingList)
            #expect(orphans.isEmpty, "I3 orphan pending items remain: \(orphans); \(note)")
            #expect(durablePendingList.isEmpty, "I3 pendingList not drained on fault-free online start; \(note)")
            #expect(items.isEmpty, "I3 signOutToken items remain after fault-free online start; \(note)")
        }
    }
}
