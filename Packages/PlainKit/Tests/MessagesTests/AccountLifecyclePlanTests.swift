import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Unit tests of `AccountLifecycle.plan` / `AccountLifecycle.owed` and a 40-seed property test
/// driving the shared `AccountLifecycle.run` executor over `InMemorySecretStore`, `ResetProofVault`,
/// and a model server with injected Keychain, disk and network failures (docs/messages-auth.md §7.8).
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
            vault: [Self.t3: .init(.proof, Self.b)]
        )
        let steps = AccountLifecycle.plan(state, .signIn(account: Self.a, tokenID: Self.t4))
        #expect(steps == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.ensureHeld(Self.t2), onFailure: .abort),
            .init(.writeSession(account: Self.a, tokenID: Self.t4), onFailure: .abort),
            .init(.releaseCheck, onFailure: .continueAndOwe),
            .init(.forget(except: Self.a), onFailure: .continueAndOwe),
        ])
        let writeIdx = steps.firstIndex { $0.step == .writeSession(account: Self.a, tokenID: Self.t4) }!
        let releaseIdx = steps.firstIndex { $0.step == .releaseCheck }!
        let forgetIdx = steps.firstIndex { $0.step == .forget(except: Self.a) }!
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
            vault: [Self.t3: .init(.proof, Self.a)]
        )
        let steps = AccountLifecycle.plan(state, .confirmSwitch(to: Self.b, tokenID: Self.t4))
        #expect(steps == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.ensureHeld(Self.t2), onFailure: .abort),
            .init(.erase(deleteAccountKey: false), onFailure: .abort),
            .init(.writeSession(account: Self.b, tokenID: Self.t4), onFailure: .abort),
            .init(.releaseCheck, onFailure: .continueAndOwe),
            .init(.forget(except: Self.b), onFailure: .continueAndOwe),
        ])
        let ensure1Idx = steps.firstIndex { $0.step == .ensureHeld(Self.t1) }!
        let ensure2Idx = steps.firstIndex { $0.step == .ensureHeld(Self.t2) }!
        let eraseIdx = steps.firstIndex { $0.step == .erase(deleteAccountKey: false) }!
        let writeIdx = steps.firstIndex { $0.step == .writeSession(account: Self.b, tokenID: Self.t4) }!
        let releaseIdx = steps.firstIndex { $0.step == .releaseCheck }!
        let forgetIdx = steps.firstIndex { $0.step == .forget(except: Self.b) }!
        #expect(ensure1Idx < eraseIdx)
        #expect(ensure2Idx < eraseIdx)
        #expect(eraseIdx < writeIdx)
        #expect(writeIdx < releaseIdx)
        #expect(writeIdx < forgetIdx)
    }

    @Test func signOutProtectsTokensBeforeKeepPendingEraseAndReleaseCheck() {
        let liveState = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1,
            checkTokenID: Self.t2
        )
        #expect(AccountLifecycle.plan(liveState, .signOut) == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.ensureHeld(Self.t2), onFailure: .abort),
            .init(.keepPending(Self.t1), onFailure: .abort),
            .init(.erase(deleteAccountKey: false), onFailure: .continueAndOwe),
            .init(.releaseCheck, onFailure: .continueAndOwe),
        ])

        let invalidState = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: true, fileNamesSessionItem: false),
            sessionItemTokenID: Self.t1,
            checkTokenID: Self.t1
        )
        #expect(AccountLifecycle.plan(invalidState, .signOut) == [
            .init(.sweep(ending: true), onFailure: .abort),
            .init(.ensureHeld(Self.t1), onFailure: .abort),
            .init(.erase(deleteAccountKey: false), onFailure: .continueAndOwe),
            .init(.releaseCheck, onFailure: .continueAndOwe),
        ])
    }

    @Test func deleteAccountPlansEraseAndDeleteEverythingAsContinueAndOwe() {
        let state = AccountLifecycle.State(
            session: .init(account: Self.a, tokenID: Self.t1, invalid: false, fileNamesSessionItem: true),
            sessionItemTokenID: Self.t1
        )
        #expect(AccountLifecycle.plan(state, .deleteAccount) == [
            .init(.erase(deleteAccountKey: true), onFailure: .continueAndOwe),
            .init(.deleteEverything(account: Self.a), onFailure: .continueAndOwe),
        ])
        #expect(AccountLifecycle.plan(AccountLifecycle.State(), .deleteAccount).isEmpty)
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
        // Unlisted live vault token (not in pending items or list) -> .keepPending only.
        let unlisted = AccountLifecycle.State(
            session: session,
            sessionItemTokenID: Self.t1,
            vault: [Self.t2: .init(.toAsk, Self.a)]
        )
        let unlistedSteps = AccountLifecycle.plan(unlisted, .answered(tokenID: Self.t2, word: .live))
        #expect(unlistedSteps == [.init(.keepPending(Self.t2), onFailure: .continueAndOwe)])
        #expect(!unlistedSteps.contains { if case .signOutOnServer = $0.step { true } else { false } })

        // Orphan live vault token (present as .signOutToken item, missing from list) -> .listOrphan only.
        let orphan = AccountLifecycle.State(
            session: session,
            sessionItemTokenID: Self.t1,
            vault: [Self.t2: .init(.toAsk, Self.a)],
            pendingItems: [Self.t2]
        )
        let orphanSteps = AccountLifecycle.plan(orphan, .answered(tokenID: Self.t2, word: .live))
        #expect(orphanSteps == [.init(.listOrphan(Self.t2), onFailure: .continueAndOwe)])
        #expect(!orphanSteps.contains { if case .signOutOnServer = $0.step { true } else { false } })

        // Current live session -> ignored.
        let ownInVault = AccountLifecycle.State(
            session: session,
            sessionItemTokenID: Self.t1,
            vault: [Self.t1: .init(.toAsk, Self.a)]
        )
        #expect(AccountLifecycle.plan(ownInVault, .answered(tokenID: Self.t1, word: .live)).isEmpty)

        // Already listed pending -> ignored (retry owns signing it out).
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
            vault: [Self.t1: .init(.toAsk, Self.a)]
        )
        #expect(AccountLifecycle.plan(state, .answered(tokenID: Self.t1, word: .accountDeleted)) == [
            .init(.erase(deleteAccountKey: true), onFailure: .continueAndOwe),
            .init(.deleteEverything(account: Self.a), onFailure: .continueAndOwe),
        ])
        #expect(AccountLifecycle.plan(state, .answered(tokenID: Self.t1, word: .expired)) == [
            .init(.recordAnswer(Self.t1, .no), onFailure: .abort),
            .init(.dropCheck, onFailure: .continueAndOwe),
        ])
        #expect(AccountLifecycle.plan(state, .answered(tokenID: Self.t1, word: .ended(.proof(Self.a, endedMs: 99)))) == [
            .init(.recordAnswer(Self.t1, .proof(Self.a, endedMs: 99)), onFailure: .continueAndOwe),
        ])
        // Late answer for a token no longer in the vault and not the active check -> no-op.
        #expect(AccountLifecycle.plan(state, .answered(tokenID: Self.t4, word: .ended(.proof(Self.a, endedMs: 99)))).isEmpty)
    }

    @Test func signOutConfirmedRecordsWordWithAbortBeforeDropPending() {
        let state = AccountLifecycle.State(pendingList: [Self.t1], pendingItems: [Self.t1])
        #expect(AccountLifecycle.plan(state, .signOutConfirmed(tokenID: Self.t1, word: .cannotSay)) == [
            .init(.recordAnswer(Self.t1, .cannotSay), onFailure: .abort),
            .init(.dropPending(Self.t1), onFailure: .continueAndOwe),
        ])
        #expect(AccountLifecycle.plan(state, .signOutConfirmed(tokenID: Self.t1, word: .proof(Self.a, endedMs: 42))) == [
            .init(.recordAnswer(Self.t1, .proof(Self.a, endedMs: 42)), onFailure: .abort),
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

        // All five owed clean-ups present together.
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
            pendingDeletes: [Self.b]
        )
        let owed = AccountLifecycle.owed(messy)
        #expect(owed.allSatisfy { $0.policy == .continueAndOwe })
        #expect(owed.contains { $0.step == .deleteEverything(account: Self.b) })
        #expect(owed.contains { $0.step == .releaseCheck })
        #expect(owed.contains { $0.step == .forget(except: Self.a) })
        #expect(owed.contains { $0.step == .listOrphan(Self.t3) })
        #expect(owed.contains { $0.step == .keepPending(Self.t4) })
        let listOrphanIdx = owed.firstIndex { $0.step == .listOrphan(Self.t3) }!
        let keepPendingIdx = owed.firstIndex { $0.step == .keepPending(Self.t4) }!
        let signOutOrphanIdx = owed.firstIndex { $0.step == .signOutOnServer(Self.t3) }!
        let signOutLiveIdx = owed.firstIndex { $0.step == .signOutOnServer(Self.t4) }!
        #expect(listOrphanIdx < signOutOrphanIdx)
        #expect(keepPendingIdx < signOutLiveIdx)

        // Inventory row T9: session file does not name the token in `.session` -> never forgets.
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

    // MARK: Property test (40 seeds, >= 40 steps each, shared executor)

    @Test(arguments: 0..<40)
    func theLifecycleKeepsItsPromises(seed: Int) async throws {
        let rng = SeededRNG(state: UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 &+ 0x517C_C1B7_2722_0A95)
        let harness = ModelHarness(rng: rng)
        try await harness.runSequence(seed: seed, steps: 50)
    }
}

// MARK: - Property test model and shared-executor harness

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

private enum ModelFaultError: Error {
    case pendingListWrite
    case network
}

private func faultMatches(_ item: SecretItem, _ kinds: Set<String>) -> Bool {
    switch item {
    case .resetProof: kinds.contains("vault")
    case .endedSession: kinds.contains("check")
    case .session: kinds.contains("session")
    case .signOutToken: kinds.contains("signOut")
    case .accountKey, .syncedAccountKey, .localAccountKey, .pendingAccountKey, .keptAccountKey:
        kinds.contains("accountKey")
    default: false
    }
}

/// Drives `AccountLifecycle.run` (the exact same planner and executor as `MessagesEngine`) over
/// `InMemorySecretStore`, `ResetProofVault`, and an in-memory model server with per-step fault
/// injection, verifying invariants I1-I4 after every event and after every fault-free `.start`.
private actor ModelHarness: AccountLifecycleExecutor {
    enum ServerEnded: Equatable, Sendable {
        case proof(account: ID16, endedMs: UInt64)
        case removed
        case expired
        case accountDeleted
        case cannotSay
    }

    struct Faults: Sendable, CustomStringConvertible {
        var readRefused: Set<String> = []
        var writeRefused: Set<String> = []
        var deleteRefused: Set<String> = []
        var listingRefused = false
        var pendingListWriteRefused = false
        var networkOffline = false

        static let none = Faults()

        var description: String {
            "r=\(readRefused.sorted()) w=\(writeRefused.sorted()) d=\(deleteRefused.sorted()) list=\(listingRefused) listFile=\(pendingListWriteRefused) net=\(networkOffline)"
        }
    }

    var rng: SeededRNG
    let store = InMemorySecretStore()
    var vault: ResetProofVault { ResetProofVault(store) }

    // Durable phone files & engine memory mirrored faithfully.
    var session: AccountLifecycle.State.Session?
    var pendingList: [ID16] = []
    var pendingDeletes: Set<ID16> = []
    var liveTokens: Set<ID16> = []
    var signingOutIDs: Set<ID16> = []
    var vaultGeneration = 0
    var sessionEpoch = 0
    var clockMs: UInt64 = 100_000

    // Model server.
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

    // Per-transition inputs.
    var faults = Faults.none
    var adoptRaw: Data?
    var statusTokens: [ID16: Data] = [:]
    var statusGeneration = 0
    var statusEpoch = 0
    var statusCheck: Data?
    var signOutRaw: [ID16: Data] = [:]
    var lastStartFreshTokens: [Data]?

    init(rng: SeededRNG) {
        self.rng = rng
        var localRNG = rng
        let a = localRNG.nextID16()
        let b = localRNG.nextID16()
        self.rng = localRNG
        self.activeAccounts = [a, b]
    }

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

    private func applyFaults(_ next: Faults) {
        faults = next
        let r = next.readRefused, w = next.writeRefused, d = next.deleteRefused
        if r.isEmpty {
            store.refusesRead = nil
        } else {
            store.refusesRead = { @Sendable (item: SecretItem) -> Bool in faultMatches(item, r) }
        }
        if w.isEmpty {
            store.refusesWrite = nil
        } else {
            store.refusesWrite = { @Sendable (item: SecretItem) -> Bool in faultMatches(item, w) }
        }
        if d.isEmpty {
            store.refusesDelete = nil
        } else {
            store.refusesDelete = { @Sendable (item: SecretItem) -> Bool in faultMatches(item, d) }
        }
        if next.listingRefused {
            store.refusesListing = { @Sendable () -> Bool in true }
        } else {
            store.refusesListing = nil
        }
    }

    private func withoutFaults<T>(_ body: () throws -> T) rethrows -> T {
        let saved = faults
        applyFaults(.none)
        defer { applyFaults(saved) }
        return try body()
    }

    private func randomFaults() -> Faults {
        // 35% fault-free steps, 65% steps with one or more injected failures.
        if rng.next() % 100 < 35 { return .none }
        let items = ["vault", "check", "session", "signOut", "accountKey"]
        func subset() -> Set<String> { Set(items.filter { _ in rng.next() % 5 == 0 }) }
        return Faults(
            readRefused: subset(),
            writeRefused: subset(),
            deleteRefused: subset(),
            listingRefused: rng.next() % 8 == 0,
            pendingListWriteRefused: rng.next() % 5 == 0,
            networkOffline: rng.next() % 3 == 0
        )
    }

    private func ensureAccountKeyExists(for account: ID16) {
        withoutFaults {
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

    // MARK: AccountLifecycleExecutor

    func lifecycleState() async -> AccountLifecycle.State {
        let rawSession = (try? store.read(.session)).flatMap { $0 }
        let sessionItemID = rawSession.flatMap(AccountLifecycle.tokenID(of:))
        let storedSession: AccountLifecycle.State.Session? = session.map { s in
            let namesItem = s.tokenID != nil && sessionItemID == s.tokenID
            return AccountLifecycle.State.Session(
                account: s.account,
                tokenID: s.tokenID,
                invalid: s.invalid,
                fileNamesSessionItem: namesItem
            )
        }
        let checkID = (try? vault.check()).flatMap { $0 }.flatMap(AccountLifecycle.tokenID(of:))
        let vaultEntries = (try? store.resetProofNames()).map(AccountLifecycle.vaultEntries(from:)) ?? [:]
        let pendingItems = Set((try? store.signOutTokenIDs()) ?? [])
        return AccountLifecycle.State(
            session: storedSession,
            sessionItemTokenID: sessionItemID,
            checkTokenID: checkID,
            vault: vaultEntries,
            pendingList: pendingList,
            pendingItems: pendingItems,
            liveTokens: liveTokens,
            pendingDeletes: pendingDeletes
        )
    }

    func beginStatusCheck(ids: [ID16]) async {
        var tokens: [ID16: Data] = [:]
        for raw in (try? vault.toCheck(nowMs: clockMs)) ?? [] {
            if let id = AccountLifecycle.tokenID(of: raw) { tokens[id] = raw }
        }
        let check = session?.invalid == true ? (try? vault.check()).flatMap { $0 } : nil
        if let check, let id = AccountLifecycle.tokenID(of: check) { tokens[id] = check }
        for id in ids where tokens[id] == nil {
            if let raw = tokenBytes(for: id) { tokens[id] = raw }
        }
        statusTokens = tokens
        statusGeneration = vaultGeneration
        statusEpoch = sessionEpoch
        statusCheck = check
    }

    func askStatus(of id: ID16) async -> AccountLifecycle.StatusWord? {
        guard !faults.networkOffline, vaultGeneration == statusGeneration, let raw = statusTokens[id] else {
            return nil
        }
        if liveSessions[id] != nil {
            return .live
        }
        let isActiveCheck = raw == statusCheck
            && sessionEpoch == statusEpoch
            && session?.invalid == true
            && (try? vault.check()).flatMap({ $0 }) == statusCheck
        switch endedSessions[id] {
        case .proof(let account, let endedMs)?:
            return .ended(.proof(account, endedMs: endedMs))
        case .cannotSay?:
            return .ended(.cannotSay)
        case .removed?:
            return .ended(.no)
        case .accountDeleted?:
            return isActiveCheck ? .accountDeleted : .ended(.no)
        case .expired?, nil:
            return isActiveCheck ? .expired : .ended(.no)
        }
    }

    func signOutOnServer(_ id: ID16) async throws -> AccountLifecycle.SignOutConfirmation? {
        guard pendingList.contains(id), !signingOutIDs.contains(id) else { return nil }
        signingOutIDs.insert(id)
        let raw: Data?
        do {
            raw = try store.read(.signOutToken(id))
        } catch {
            signingOutIDs.remove(id)
            throw error
        }
        guard let raw else {
            return AccountLifecycle.SignOutConfirmation(word: nil)
        }
        if faults.networkOffline {
            signingOutIDs.remove(id)
            return nil
        }
        signOutRaw[id] = raw
        let generation = vaultGeneration
        // Mirror `finishSignOut`: `DELETE /devices/me/push` returns 401 when already ended, so
        // `POST /auth/sign-out` is only called while the session is live on the server.
        if liveSessions[id] == nil {
            let word: ResetProofVault.Word = switch endedSessions[id] {
            case .proof(let account, let endedMs)?: .proof(account, endedMs: endedMs)
            case .cannotSay?: .cannotSay
            default: .no
            }
            return AccountLifecycle.SignOutConfirmation(word: vaultGeneration == generation ? word : nil)
        }
        liveSessions[id] = nil
        signOutCounts[id, default: 0] += 1
        return AccountLifecycle.SignOutConfirmation(word: vaultGeneration == generation ? .cannotSay : nil)
    }

    func cancelSignOutInFlight(_ id: ID16) async {
        signingOutIDs.remove(id)
    }

    func noteLiveToken(_ id: ID16) async {
        liveTokens.insert(id)
    }

    func clearLiveToken(_ id: ID16) async {
        liveTokens.remove(id)
    }

    nonisolated func logContinueError(_ step: AccountLifecycle.Step, _ error: any Error) {}

    func perform(_ step: AccountLifecycle.Step) async throws {
        switch step {
        case .sweep(let ending):
            let live = !ending && session.map { !$0.invalid } == true
            try vault.sweep(holder: { self.holder(for: $0) }, liveSession: live, nowMs: clockMs)

        case .ensureHeld(let id):
            guard try store.resetProofNames().contains(where: { $0.id == id }) else {
                throw SecretStoreError.notKept
            }

        case .deleteInvalidSession(let id):
            guard let raw = try store.read(.session), AccountLifecycle.tokenID(of: raw) == id else { return }
            try vault.ensureHeld(raw)
            try store.delete(.session)

        case .writeSession(let account, let tokenID):
            guard let raw = adoptRaw else { return }
            try store.write(.session, raw)
            sessionEpoch += 1
            session = AccountLifecycle.State.Session(
                account: account,
                tokenID: tokenID,
                invalid: false,
                fileNamesSessionItem: true
            )
            // Oracle (I1): another account's session has now been written, so other accounts'
            // proofs may legitimately be forgotten.
            for other in trackedProofs.keys where other != account {
                trackedProofs[other] = nil
            }

        case .releaseCheck:
            try vault.releaseCheck()

        case .dropCheck:
            try vault.dropCheck()

        case .forget(let account):
            let pendingItems = Set((try? store.signOutTokenIDs()) ?? [])
            let names = try store.resetProofNames()
            let entries = AccountLifecycle.vaultEntries(from: names)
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
            if !pendingList.contains(id) {
                if !faults.pendingListWriteRefused {
                    pendingList.append(id)
                }
            }

        case .listOrphan(let id):
            if !pendingList.contains(id) {
                if faults.pendingListWriteRefused { throw ModelFaultError.pendingListWrite }
                pendingList.append(id)
            }

        case .recordAnswer(let id, let word):
            guard let raw = signOutRaw[id] ?? statusTokens[id] ?? tokenBytes(for: id) else { return }
            try vault.record(raw, .answered(word, holder(for: raw)), nowMs: clockMs)

        case .dropPending(let id):
            defer { signingOutIDs.remove(id) }
            var firstError: (any Error)?
            do { try store.delete(.signOutToken(id)) } catch { firstError = error }
            if pendingList.contains(id) {
                if faults.pendingListWriteRefused {
                    if firstError == nil { firstError = ModelFaultError.pendingListWrite }
                } else {
                    pendingList.removeAll { $0 == id }
                }
            }
            liveTokens.remove(id)
            if let firstError { throw firstError }

        case .erase(let deleteAccountKey):
            sessionEpoch += 1
            let erasingAccount = session?.account
            if deleteAccountKey, let account = erasingAccount {
                vaultGeneration += 1
                liveTokens.removeAll()
                pendingDeletes.insert(account)
                deletedAccounts.insert(account)
                trackedProofs.removeAll()
            } else if !deleteAccountKey {
                try? store.deleteDeviceItems()
            }
            session = nil

        case .deleteEverything(let account):
            var firstError: (any Error)?
            func attempt(_ body: () throws -> Void) {
                do { try body() } catch { if firstError == nil { firstError = error } }
            }
            if session == nil || session?.account == account {
                vaultGeneration += 1
                attempt { try store.deleteEverything(account: account) }
                attempt { try vault.dropCheck() }
            } else {
                attempt { try store.delete(.pendingAccountKey(account)) }
                attempt { try store.delete(.pendingReplacedKey(account)) }
                attempt { try store.delete(.localAccountKey(account)) }
                attempt { try store.delete(.replacedAccountKey(account)) }
                attempt { try store.delete(.madeAccountKeyID(account)) }
                do {
                    for key in try store.syncedAccountKeyIDs(account) {
                        attempt { try store.delete(.syncedAccountKey(account, key)) }
                    }
                } catch { if firstError == nil { firstError = error } }
                do {
                    for key in try store.keptAccountKeyIDs(account) {
                        attempt { try store.delete(.keptAccountKey(account, key)) }
                    }
                } catch { if firstError == nil { firstError = error } }
                attempt { try store.delete(.accountKey(account)) }
            }
            if let firstError { throw firstError }
            pendingDeletes.remove(account)

        case .readStartFreshTokens(let account):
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
            lastStartFreshTokens = read

        case .askStatus, .signOutOnServer:
            break
        }
    }

    private func tokenBytes(for id: ID16) -> Data? {
        if let raw = (try? store.read(.session)).flatMap({ $0 }), AccountLifecycle.tokenID(of: raw) == id { return raw }
        if let raw = (try? store.read(.endedSession)).flatMap({ $0 }), AccountLifecycle.tokenID(of: raw) == id { return raw }
        if let names = try? store.resetProofNames() {
            for name in names where name.id == id {
                if let raw = (try? store.read(.resetProof(name))).flatMap({ $0 }), AccountLifecycle.tokenID(of: raw) == id {
                    return raw
                }
            }
        }
        if let raw = (try? store.read(.signOutToken(id))).flatMap({ $0 }), AccountLifecycle.tokenID(of: raw) == id { return raw }
        return nil
    }

    // MARK: Driver loop and invariants I1-I4

    func runSequence(seed: Int, steps: Int) async throws {
        var history: [String] = []
        for stepIndex in 0..<steps {
            clockMs += 1 + rng.next() % 50
            let nextFaults = randomFaults()
            applyFaults(nextFaults)
            let op = Int(rng.next() % 11)
            var label = ""
            switch op {
            case 0, 1:
                // Sign in (same account if signed in, else random active account).
                let account = session?.account ?? activeAccounts[Int(rng.next() % UInt64(activeAccounts.count))]
                ensureAccountKeyExists(for: account)
                let (id, raw) = makeToken()
                liveSessions[id] = account
                adoptRaw = raw
                label = "signIn(\(account.hex.prefix(4)))"
                try? await AccountLifecycle.run(.signIn(account: account, tokenID: id), on: self)
                adoptRaw = nil

            case 2:
                // Account switch to the other active account.
                let other = activeAccounts.first { $0 != session?.account } ?? activeAccounts[0]
                ensureAccountKeyExists(for: other)
                let (id, raw) = makeToken()
                liveSessions[id] = other
                adoptRaw = raw
                label = "confirmSwitch(\(other.hex.prefix(4)))"
                try? await AccountLifecycle.run(.confirmSwitch(to: other, tokenID: id), on: self)
                adoptRaw = nil

            case 3:
                // Sign out.
                label = "signOut"
                let signingOutLiveID: ID16? = if let s = session, !s.invalid {
                    withoutFaults { (try? store.read(.session)).flatMap { $0 }.flatMap(AccountLifecycle.tokenID(of:)) }
                } else {
                    nil
                }
                do {
                    try await AccountLifecycle.run(.signOut, on: self)
                    if let id = signingOutLiveID, liveSessions[id] != nil {
                        signedOutTokens.insert(id)
                    }
                } catch {}
                if !pendingList.isEmpty, rng.next() % 2 == 0 {
                    try? await AccountLifecycle.run(.retryPending, on: self)
                }

            case 4:
                // Remote Start Fresh ends the current live session as the current run's proof.
                label = "remoteReplace"
                try await simulateRemoteStartFresh()

            case 5:
                // Start Fresh (including occasional candidate overflow > sendLimit).
                label = "startFresh"
                try await simulateStartFresh(seed: seed, step: stepIndex, history: history)

            case 6:
                // Delete Account (for the currently signed-in account).
                if let account = session?.account {
                    label = "deleteAccount(\(account.hex.prefix(4)))"
                    deleteAccountOnServer(account)
                    try? await AccountLifecycle.run(.deleteAccount, on: self)
                    replaceDeletedAccount(account)
                } else {
                    label = "start(noAccountToDelete)"
                    try? await AccountLifecycle.run(.start, on: self)
                }

            case 7:
                // App start with current faults.
                label = "start"
                try? await AccountLifecycle.run(.start, on: self)

            case 8:
                // Pending retry with current faults.
                label = "retryPending"
                try? await AccountLifecycle.run(.retryPending, on: self)

            case 9:
                // Server expires one existing proof (tests server's "no" branch of I1).
                label = "serverExpire"
                expireOneProofOnServer()

            default:
                // Inject a candidate overflow (> sendLimit toAsk tokens) for the signed-in account,
                // then immediately exercise Start Fresh under the current faults.
                label = "overflowStartFresh"
                injectOverflowCandidates()
                try await simulateStartFresh(seed: seed, step: stepIndex, history: history)
            }

            history.append("\(stepIndex):\(label)[\(nextFaults)]")
            try assertStepInvariants(note: "seed \(seed) after \(history.last!)")

            // Periodic fault-free `.start` to verify recovery promises I1-I3 mid-sequence.
            if (stepIndex + 1) % 6 == 0 {
                applyFaults(.none)
                try await AccountLifecycle.run(.start, on: self)
                history.append("\(stepIndex):cleanStart")
                try assertCleanStartInvariants(note: "seed \(seed) cleanStart at step \(stepIndex); \(history.suffix(8).joined(separator: " -> "))")
            }
        }

        // Final fault-free `.start` at the end of the sequence.
        applyFaults(.none)
        try await AccountLifecycle.run(.start, on: self)
        try assertCleanStartInvariants(note: "seed \(seed) final cleanStart; \(history.suffix(10).joined(separator: " -> "))")
    }

    private func simulateRemoteStartFresh() async throws {
        guard let s = session, !s.invalid else { return }
        let raw = withoutFaults { (try? store.read(.session)).flatMap { $0 } }
        guard let raw, let id = AccountLifecycle.tokenID(of: raw), liveSessions[id] == s.account else { return }
        let endedMs = nextServerMs()
        liveSessions[id] = nil
        endedSessions[id] = .proof(account: s.account, endedMs: endedMs)
        currentRunProof[s.account] = id
        proofEndedMs[id] = endedMs
        trackedProofs[s.account, default: []].insert(id)

        // Half the time the phone hears the 401 right away (mirroring `handleSessionError`);
        // half the time it stays unheard in `.session` until a later step sweeps it.
        if rng.next() % 2 == 0 {
            let word: ResetProofVault.Word = rng.next() % 3 == 0 ? .cannotSay : .proof(s.account, endedMs: endedMs)
            var recorded = false
            do {
                try vault.sweep(holder: { self.holder(for: $0) }, liveSession: true, nowMs: clockMs)
                try vault.record(raw, .answered(word, holder(for: raw)), nowMs: clockMs)
                recorded = true
            } catch {}
            try? vault.keepCheck(raw)
            session?.invalid = true
            if recorded {
                try? store.delete(.session)
            }
        }
    }

    private func injectOverflowCandidates() {
        guard let s = session, !s.invalid else { return }
        withoutFaults {
            // Add enough `toAsk` tokens so candidates exceed `ResetProofName.sendLimit` (16),
            // including one token that is the account's new current run's proof if none is held yet.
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

    private func simulateStartFresh(seed: Int, step: Int, history: [String]) async throws {
        guard let s = session, !s.invalid else { return }
        let account = s.account
        let current = currentRunProof[account]
        let heldCurrentBefore: Bool = withoutFaults {
            guard let current, let raw = rawByID[current] else { return false }
            guard let candidates = try? vault.startFreshCandidates(account, nowMs: clockMs) else { return false }
            return candidates.proofs.contains(raw) || candidates.toAsk.contains(raw)
        }
        let sentBefore = startFreshSent.count
        let hadKeychainReadFault = faults.readRefused.contains("vault") || faults.listingRefused
        lastStartFreshTokens = nil
        do {
            try await AccountLifecycle.run(.startFresh, on: self)
            let tokens = try #require(lastStartFreshTokens, "Start Fresh succeeded without reading tokens")
            let sentIDs = tokens.compactMap(AccountLifecycle.tokenID(of:))
            startFreshSent.append((account: account, tokens: sentIDs))
            // I4: sent list stays within sendLimit and always contains the current run's token
            // whenever the phone holds it.
            #expect(sentIDs.count <= ResetProofName.sendLimit, "I4 sendLimit exceeded; seed \(seed) step \(step)")
            if heldCurrentBefore, let current, currentRunProof[account] == current {
                #expect(sentIDs.contains(current), "I4 current run's token omitted; seed \(seed) step \(step) \(history.suffix(6))")
                let entriesAfter = withoutFaults {
                    (try? store.resetProofNames()).map(AccountLifecycle.vaultEntries(from:)) ?? [:]
                }
                if entriesAfter[current]?.kind == .proof {
                    #expect(sentIDs.first == current, "I4 current run's proof was not first; seed \(seed) step \(step)")
                }
            }
        } catch let error as MessagesError {
            // I4: failed Start Fresh sends nothing; an unresolved overflow fails with `.offline`.
            #expect(startFreshSent.count == sentBefore, "I4 failed Start Fresh still sent; seed \(seed) step \(step)")
            if !hadKeychainReadFault {
                #expect(error == .offline, "I4 expected .offline on unresolved overflow, got \(error); seed \(seed) step \(step)")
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
            // Next newest remaining proof of this account, if any.
            let remaining = endedSessions.compactMap { tokenID, ended -> (ID16, UInt64)? in
                if case .proof(let owner, let ms) = ended, owner == account { return (tokenID, ms) }
                return nil
            }
            currentRunProof[account] = remaining.max { $0.1 < $1.1 }?.0
        }
    }

    // MARK: Invariant assertions

    private func phoneHolds(_ id: ID16) throws -> Bool {
        try withoutFaults {
            if let raw = try store.read(.session), AccountLifecycle.tokenID(of: raw) == id { return true }
            if let raw = try store.read(.endedSession), AccountLifecycle.tokenID(of: raw) == id { return true }
            if try store.signOutTokenIDs().contains(id) { return true }
            if try store.resetProofNames().contains(where: { $0.id == id }) { return true }
            return false
        }
    }

    private func assertStepInvariants(note: String) throws {
        // I1: a proof token is never lost except by the server's no, the room of 8 by server time,
        // Delete Account, or another account's session being written.
        let vaultNames = try withoutFaults { try store.resetProofNames() }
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
                    // Legitimately evicted by the room of 8 by server time.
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
        try withoutFaults {
            // 1. No check credential with a valid session (or when signed out).
            if session == nil || session?.invalid == false {
                #expect(try store.read(.endedSession) == nil, "I3 leftover check credential; \(note)")
            }
            // 2. No other account's entries once another account's session is written.
            if let s = session, !s.invalid, s.fileNamesSessionItem {
                let foreign = try store.resetProofNames().filter {
                    $0.account != s.account && $0.account != ResetProofVault.unknownAccount
                }
                #expect(foreign.isEmpty, "I3 other account's vault entries remain: \(foreign); \(note)")
            }
            // 3. No account key after Delete Account.
            #expect(pendingDeletes.isEmpty, "I3 pendingDeletes not cleared; \(note)")
            for account in deletedAccounts {
                #expect(try store.read(.accountKey(account)) == nil, "I3 accountKey remained after Delete Account; \(note)")
                #expect(try store.syncedAccountKeyIDs(account).isEmpty, "I3 syncedAccountKey remained after Delete Account; \(note)")
                #expect(try !store.localAccountKeyAccounts().contains(account), "I3 localAccountKey remained after Delete Account; \(note)")
                #expect(try store.keptAccountKeyIDs(account).isEmpty, "I3 keptAccountKey remained after Delete Account; \(note)")
                #expect(try store.read(.pendingAccountKey(account)) == nil, "I3 pendingAccountKey remained after Delete Account; \(note)")
            }
            // 4. No orphan pending item (and with network up, no pending sign-outs left at all).
            let items = try Set(store.signOutTokenIDs())
            let orphans = items.subtracting(pendingList)
            #expect(orphans.isEmpty, "I3 orphan pending items remain: \(orphans); \(note)")
            #expect(pendingList.isEmpty, "I3 pendingList not drained on fault-free online start; \(note)")
            #expect(items.isEmpty, "I3 signOutToken items remain after fault-free online start; \(note)")
        }
    }
}
