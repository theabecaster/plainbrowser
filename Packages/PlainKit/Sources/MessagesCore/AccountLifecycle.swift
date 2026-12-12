import Foundation

/// Pure transition planner for Messages' session, reset-proof vault, pending sign-outs, and
/// account-deletion lifecycle (docs/messages-auth.md §7.8).
///
/// One owner plans every lifecycle transition from a snapshot of durable facts (`State`) and an
/// `Event` into ordered `PlannedStep`s, each carrying a `FailurePolicy` (`.abort` or
/// `.continueAndOwe`). The engine only reads `State`, asks `plan`, and executes the steps through
/// `run` / `execute`. No Keychain, file, network or clock call lives here.
public enum AccountLifecycle {
    /// The durable facts the planner needs, read in one go before planning.
    public struct State: Equatable, Sendable {
        /// What the session file says on disk.
        public struct Session: Equatable, Sendable {
            public var account: ID16
            /// The token id recorded in `session.json`, if any.
            public var tokenID: ID16?
            /// True when the session ended on the server (`StoredSession.invalid`).
            public var invalid: Bool
            /// True when `session.json` names the token currently in Keychain `.session`
            /// (inventory row T9: only then does the file say who is signed in here).
            public var fileNamesSessionItem: Bool

            public init(
                account: ID16,
                tokenID: ID16? = nil,
                invalid: Bool = false,
                fileNamesSessionItem: Bool = false
            ) {
                self.account = account
                self.tokenID = tokenID
                self.invalid = invalid
                self.fileNamesSessionItem = fileNamesSessionItem
            }
        }

        /// The session file's state, or nil when signed out / no session file exists.
        public var session: Session?
        /// The token id currently held in Keychain `.session`, or nil.
        public var sessionItemTokenID: ID16?
        /// The check credential's token id (Keychain `.endedSession`), or nil.
        public var checkTokenID: ID16?
        /// Vault entries by token id (`ResetProofVault.Entry`), reduced from `ResetProofVault`'s names.
        public var vault: [ID16: ResetProofVault.Entry]
        /// Pending sign-out token ids listed in `signouts.json`, in order.
        public var pendingList: [ID16]
        /// Pending sign-out token ids present as `.signOutToken(id)` Keychain items.
        public var pendingItems: Set<ID16>
        /// Token ids the server last said are live (HTTP 200 on `/v1/account/status`), or live
        /// signed-out tokens whose pending sign-out could not be persisted yet.
        public var liveTokens: Set<ID16>
        /// Accounts whose Delete Account (`deleteEverything`) did not finish yet.
        public var pendingDeletes: Set<ID16>

        public init(
            session: Session? = nil,
            sessionItemTokenID: ID16? = nil,
            checkTokenID: ID16? = nil,
            vault: [ID16: ResetProofVault.Entry] = [:],
            pendingList: [ID16] = [],
            pendingItems: Set<ID16> = [],
            liveTokens: Set<ID16> = [],
            pendingDeletes: Set<ID16> = []
        ) {
            self.session = session
            self.sessionItemTokenID = sessionItemTokenID
            self.checkTokenID = checkTokenID
            self.vault = vault
            self.pendingList = pendingList
            self.pendingItems = pendingItems
            self.liveTokens = liveTokens
            self.pendingDeletes = pendingDeletes
        }
    }

    /// What the server answered to `GET /v1/account/status` for a token.
    public enum StatusWord: Equatable, Sendable {
        /// HTTP 200: the session is still live on the server.
        case live
        /// HTTP 401 `session_invalid` with reason `account_deleted`.
        case accountDeleted
        /// HTTP 401 `session_invalid` with no reason and no proof (e.g. expired row).
        case expired
        /// HTTP 401 `session_invalid` carrying a vault verdict (`proof`, `cannotSay`, or `no`).
        case ended(ResetProofVault.Word)
    }

    /// One lifecycle trigger.
    public enum Event: Equatable, Sendable {
        case signIn(account: ID16, tokenID: ID16)
        case signOut
        case confirmSwitch(to: ID16, tokenID: ID16)
        case deleteAccount
        case startFresh
        case start
        case retryPending
        case answered(tokenID: ID16, word: StatusWord)
        case signOutConfirmed(tokenID: ID16, word: ResetProofVault.Word?)
    }

    /// One effect the engine performs.
    public enum Step: Equatable, Sendable {
        /// Sweep non-vault token places into the vault (`ending: true` includes a live `.session`).
        case sweep(ending: Bool)
        /// Verify the vault holds `tokenID` before destroying a place that holds it.
        case ensureHeld(ID16)
        /// Delete an ended or signed-out session's leftover `.session` item once the vault holds it.
        case deleteInvalidSession(ID16)
        /// Write the new session token (`.session`) and session file for `account` / `tokenID`.
        case writeSession(account: ID16, tokenID: ID16)
        /// Release the check credential (`.endedSession`) once the vault holds its token.
        case releaseCheck
        /// Drop the check credential (`.endedSession`) when nothing is left to ask.
        case dropCheck
        /// Forget every vault entry except `account`'s (and unknown-account entries).
        case forget(except: ID16)
        /// Persist a pending sign-out: Keychain `.signOutToken(id)`, then `signouts.json`.
        case keepPending(ID16)
        /// Add an orphan `.signOutToken(id)` item (with no list entry) to `signouts.json`.
        case listOrphan(ID16)
        /// Ask `GET /v1/account/status` for each token id in order.
        case askStatus([ID16])
        /// Record the server's verdict for `tokenID` in `ResetProofVault`.
        case recordAnswer(ID16, ResetProofVault.Word)
        /// Run the single-owner pending sign-out call for a listed pending token.
        case signOutOnServer(ID16)
        /// Delete `.signOutToken(id)`, clear leftovers, and remove `id` from `signouts.json`.
        case dropPending(ID16)
        /// Erase local Messages state, store, and device items (`deleteAccountKey: true` notes pending delete).
        case erase(deleteAccountKey: Bool)
        /// Delete all Keychain items (including account keys and vault) for a deleted account.
        case deleteEverything(account: ID16)
        /// Read and validate Start Fresh tokens for `account` (throws offline if still over `sendLimit`).
        case readStartFreshTokens(account: ID16)
    }

    /// How the executor handles a step that throws.
    public enum FailurePolicy: Equatable, Sendable {
        /// Stop here; the transition fails and nothing destructive has run before this step.
        case abort
        /// Log and go on; what was left undone is visible in durable `State`, so the next `.start` plans it again.
        case continueAndOwe
    }

    public struct PlannedStep: Equatable, Sendable {
        public let step: Step
        public let policy: FailurePolicy

        public init(_ step: Step, onFailure policy: FailurePolicy) {
            self.step = step
            self.policy = policy
        }
    }

    /// The outcome of a confirmed pending sign-out call on the server.
    public struct SignOutConfirmation: Equatable, Sendable {
        /// What the server said of the token (`cannotSay` for a 204, the 401's word, or nil when
        /// nothing should be recorded into the vault, e.g. missing item or vault emptied meanwhile).
        public var word: ResetProofVault.Word?

        public init(word: ResetProofVault.Word?) {
            self.word = word
        }
    }

    // MARK: Pure helpers

    /// The 16-byte id of a 32-byte session token (first 16 bytes of SHA-256).
    public static func tokenID(of raw: Data) -> ID16? {
        guard raw.count == 32 else { return nil }
        return ResetProofName.id(of: raw)
    }

    /// Reduces `ResetProofVault`'s raw item names to one `Entry` per token id, using the vault's
    /// own name-selection rule (`ResetProofVault.kept`).
    public static func vaultEntries(from names: [ResetProofName]) -> [ID16: ResetProofVault.Entry] {
        Dictionary(grouping: names, by: \.id).compactMapValues { group in
            ResetProofVault.kept(group).map { ResetProofVault.Entry($0.kind, $0.account) }
        }
    }

    /// True when `id` is the token of the phone's currently valid (live) session.
    public static func isCurrentSession(_ id: ID16, in state: State) -> Bool {
        guard let session = state.session, !session.invalid else { return false }
        if let item = state.sessionItemTokenID { return id == item }
        return id == session.tokenID
    }

    private static func needsSweep(_ state: State) -> Bool {
        if state.session?.invalid != false, let id = state.sessionItemTokenID, state.vault[id] == nil {
            return true
        }
        if let id = state.checkTokenID, state.vault[id] == nil {
            return true
        }
        if state.pendingItems.contains(where: { state.vault[$0] == nil }) {
            return true
        }
        return false
    }

    /// Tokens in `liveTokens` held in the vault that are neither the current session nor listed pending.
    private static func liveUnlistedTokens(in state: State, excluding listed: Set<ID16>) -> [ID16] {
        state.liveTokens.filter { id in
            state.vault[id] != nil && !isCurrentSession(id, in: state) && !listed.contains(id)
        }.sorted()
    }

    // MARK: Planning (pure)

    /// The clean-up a `.start` adds from durable `state` alone:
    /// - sweep any unswept non-live token place into the vault;
    /// - delete a leftover `.session` item once no valid session exists;
    /// - finish `deleteEverything` after a Delete Account that could not finish;
    /// - release a check credential once a valid session exists (or when signed out);
    /// - list orphan pending items (`.signOutToken` items not in `pendingList`);
    /// - keep pending any live vault token that is neither the current session nor listed pending;
    /// - forget other accounts' entries once a valid session of another account is written;
    /// - sign out every listed pending token through the single owner (the pending list's retry).
    ///
    /// Every step in `owed` has `.continueAndOwe`: none is a prerequisite of another.
    public static func owed(_ state: State) -> [PlannedStep] {
        var steps: [PlannedStep] = []
        let wipingVault = state.session == nil && !state.pendingDeletes.isEmpty

        if !wipingVault, needsSweep(state) {
            steps.append(PlannedStep(.sweep(ending: false), onFailure: .continueAndOwe))
        }

        if !wipingVault, state.session?.invalid != false, let id = state.sessionItemTokenID {
            steps.append(PlannedStep(.deleteInvalidSession(id), onFailure: .continueAndOwe))
        }

        for account in state.pendingDeletes.sorted() {
            steps.append(PlannedStep(.deleteEverything(account: account), onFailure: .continueAndOwe))
        }

        if !wipingVault, state.checkTokenID != nil, state.session?.invalid != true {
            steps.append(PlannedStep(.releaseCheck, onFailure: .continueAndOwe))
        }

        let listed = Set(state.pendingList)
        let orphans = state.pendingItems.subtracting(listed).sorted()
        for id in orphans {
            steps.append(PlannedStep(.listOrphan(id), onFailure: .continueAndOwe))
        }

        // Persist any live unlisted vault tokens before forgetting other accounts' vault entries,
        // so an unkept live sign-out reaches `.signOutToken` before `.forget` removes its vault entry.
        let listedAfterOrphans = listed.union(orphans)
        let liveUnlisted = liveUnlistedTokens(in: state, excluding: listedAfterOrphans)
        for id in liveUnlisted {
            steps.append(PlannedStep(.keepPending(id), onFailure: .continueAndOwe))
        }

        if let s = state.session, !s.invalid, s.fileNamesSessionItem,
           state.vault.values.contains(where: { $0.account != s.account && $0.account != ResetProofVault.unknownAccount })
        {
            steps.append(PlannedStep(.forget(except: s.account), onFailure: .continueAndOwe))
        }

        var toSignOut: [ID16] = []
        var seen: Set<ID16> = []
        for id in state.pendingList + orphans + liveUnlisted where seen.insert(id).inserted {
            toSignOut.append(id)
        }
        for id in toSignOut {
            steps.append(PlannedStep(.signOutOnServer(id), onFailure: .continueAndOwe))
        }

        return steps
    }

    /// Plans the ordered steps and failure policies for `event` from durable `state`.
    public static func plan(_ state: State, _ event: Event) -> [PlannedStep] {
        switch event {
        case .signIn(let account, let tokenID):
            // A different account's local data requires explicit confirmation (`.confirmSwitch`).
            if let current = state.session, current.account != account { return [] }
            return planSessionAdoption(state, account: account, tokenID: tokenID, eraseOldAccount: false)

        case .confirmSwitch(let account, let tokenID):
            let eraseOld = state.session != nil && state.session?.account != account
            return planSessionAdoption(state, account: account, tokenID: tokenID, eraseOldAccount: eraseOld)

        case .signOut:
            var steps: [PlannedStep] = [PlannedStep(.sweep(ending: true), onFailure: .abort)]
            if let id = state.sessionItemTokenID {
                steps.append(PlannedStep(.ensureHeld(id), onFailure: .abort))
            }
            if let check = state.checkTokenID, check != state.sessionItemTokenID {
                steps.append(PlannedStep(.ensureHeld(check), onFailure: .abort))
            }
            if let s = state.session, !s.invalid, let id = state.sessionItemTokenID {
                steps.append(PlannedStep(.keepPending(id), onFailure: .abort))
            }
            steps.append(PlannedStep(.erase(deleteAccountKey: false), onFailure: .continueAndOwe))
            if state.checkTokenID != nil {
                steps.append(PlannedStep(.releaseCheck, onFailure: .continueAndOwe))
            }
            return steps

        case .deleteAccount:
            guard let s = state.session else { return [] }
            return [
                PlannedStep(.erase(deleteAccountKey: true), onFailure: .continueAndOwe),
                PlannedStep(.deleteEverything(account: s.account), onFailure: .continueAndOwe),
            ]

        case .startFresh:
            guard let s = state.session, !s.invalid else { return [] }
            let proofsCount = state.vault.values.filter { $0.kind == .proof && $0.account == s.account }.count
            let toAsk = state.vault.filter {
                $0.value.kind == .toAsk && ($0.value.account == s.account || $0.value.account == ResetProofVault.unknownAccount)
            }.map(\.key).sorted()
            var steps: [PlannedStep] = []
            if proofsCount + toAsk.count > ResetProofName.sendLimit, !toAsk.isEmpty {
                steps.append(PlannedStep(.askStatus(toAsk), onFailure: .continueAndOwe))
            }
            steps.append(PlannedStep(.readStartFreshTokens(account: s.account), onFailure: .abort))
            return steps

        case .start:
            var steps = owed(state)
            let listed = Set(state.pendingList)
            let orphans = state.pendingItems.subtracting(listed)
            let liveUnlisted = Set(liveUnlistedTokens(in: state, excluding: listed.union(orphans)))
            // Tokens that `owed`'s `.signOutOnServer` will contact on the server (those with or
            // receiving a `.signOutToken` item); a listed id with no item (T8) drops locally and
            // still needs its status asked in the vault.
            let signingOutOnServer = listed.intersection(state.pendingItems).union(orphans).union(liveUnlisted)
            let keptAccount: ID16? = if let s = state.session, !s.invalid, s.fileNamesSessionItem { s.account } else { nil }
            let wipingVault = state.session == nil && !state.pendingDeletes.isEmpty

            var toAskIDs: [ID16] = []
            var proofIDs: [ID16] = []
            var extraIDs: [ID16] = []
            if !wipingVault {
                for (id, entry) in state.vault {
                    if signingOutOnServer.contains(id) { continue }
                    if let keptAccount, entry.account != keptAccount, entry.account != ResetProofVault.unknownAccount { continue }
                    if entry.kind == .toAsk { toAskIDs.append(id) } else { proofIDs.append(id) }
                }
                let known = Set(toAskIDs).union(proofIDs)
                if state.session?.invalid != false, let id = state.sessionItemTokenID,
                   !known.contains(id), !signingOutOnServer.contains(id)
                {
                    extraIDs.append(id)
                }
                if let id = state.checkTokenID, !known.contains(id), !extraIDs.contains(id), !signingOutOnServer.contains(id) {
                    extraIDs.append(id)
                }
            }
            let ask = toAskIDs.sorted() + extraIDs.sorted() + proofIDs.sorted()
            if !ask.isEmpty {
                steps.append(PlannedStep(.askStatus(ask), onFailure: .continueAndOwe))
            }
            return steps

        case .retryPending:
            guard !state.pendingList.isEmpty else { return [] }
            var steps: [PlannedStep] = [PlannedStep(.sweep(ending: false), onFailure: .abort)]
            for id in state.pendingList {
                steps.append(PlannedStep(.signOutOnServer(id), onFailure: .continueAndOwe))
            }
            return steps

        case .answered(let id, let word):
            switch word {
            case .live:
                guard state.vault[id] != nil,
                      !isCurrentSession(id, in: state),
                      !state.pendingList.contains(id)
                else { return [] }
                if state.pendingItems.contains(id) {
                    return [PlannedStep(.listOrphan(id), onFailure: .continueAndOwe)]
                }
                return [PlannedStep(.keepPending(id), onFailure: .continueAndOwe)]

            case .accountDeleted:
                if state.session?.invalid == true, state.checkTokenID == id, let account = state.session?.account {
                    return [
                        PlannedStep(.erase(deleteAccountKey: true), onFailure: .continueAndOwe),
                        PlannedStep(.deleteEverything(account: account), onFailure: .continueAndOwe),
                    ]
                }
                guard state.vault[id] != nil else { return [] }
                return [PlannedStep(.recordAnswer(id, .no), onFailure: .continueAndOwe)]

            case .expired:
                let isActiveCheck = state.session?.invalid == true && state.checkTokenID == id
                guard isActiveCheck || state.vault[id] != nil else { return [] }
                if isActiveCheck {
                    return [
                        PlannedStep(.recordAnswer(id, .no), onFailure: .abort),
                        PlannedStep(.dropCheck, onFailure: .continueAndOwe),
                    ]
                }
                return [PlannedStep(.recordAnswer(id, .no), onFailure: .continueAndOwe)]

            case .ended(let vaultWord):
                let isActiveCheck = state.session?.invalid == true && state.checkTokenID == id
                guard isActiveCheck || state.vault[id] != nil else { return [] }
                return [PlannedStep(.recordAnswer(id, vaultWord), onFailure: .continueAndOwe)]
            }

        case .signOutConfirmed(let id, let word):
            var steps: [PlannedStep] = []
            if let word {
                steps.append(PlannedStep(.recordAnswer(id, word), onFailure: .abort))
            }
            steps.append(PlannedStep(.dropPending(id), onFailure: .continueAndOwe))
            return steps
        }
    }

    private static func planSessionAdoption(
        _ state: State, account: ID16, tokenID: ID16, eraseOldAccount: Bool
    ) -> [PlannedStep] {
        var steps: [PlannedStep] = [PlannedStep(.sweep(ending: true), onFailure: .abort)]
        if let old = state.sessionItemTokenID, old != tokenID {
            steps.append(PlannedStep(.ensureHeld(old), onFailure: .abort))
        }
        if let check = state.checkTokenID, check != state.sessionItemTokenID {
            steps.append(PlannedStep(.ensureHeld(check), onFailure: .abort))
        }
        if eraseOldAccount {
            steps.append(PlannedStep(.erase(deleteAccountKey: false), onFailure: .abort))
        }
        steps.append(PlannedStep(.writeSession(account: account, tokenID: tokenID), onFailure: .abort))
        if state.checkTokenID != nil {
            steps.append(PlannedStep(.releaseCheck, onFailure: .continueAndOwe))
        }
        // Any live unlisted vault token (e.g. an earlier Sign Out whose `.keepPending` failed) is
        // copied to `.signOutToken` before `.forget(except:)` deletes other accounts' vault entries.
        let listed = Set(state.pendingList)
        for id in liveUnlistedTokens(in: state, excluding: listed) where id != tokenID {
            if state.pendingItems.contains(id) {
                steps.append(PlannedStep(.listOrphan(id), onFailure: .continueAndOwe))
            } else {
                steps.append(PlannedStep(.keepPending(id), onFailure: .continueAndOwe))
            }
        }
        steps.append(PlannedStep(.forget(except: account), onFailure: .continueAndOwe))
        return steps
    }

    // MARK: Shared executor

    /// Executes `steps` in order according to each step's failure policy.
    public static func execute(
        _ steps: [PlannedStep],
        perform: @Sendable (Step) async throws -> Void,
        onContinueError: @Sendable (Step, any Error) -> Void = { _, _ in }
    ) async throws {
        for planned in steps {
            do {
                try await perform(planned.step)
            } catch {
                switch planned.policy {
                case .abort:
                    throw error
                case .continueAndOwe:
                    onContinueError(planned.step, error)
                }
            }
        }
    }

    /// Synchronous variant of `execute`, for purely local plans that must run with no suspension
    /// point (e.g. `account_deleted` in `handleSessionError`).
    public static func executeSync(
        _ steps: [PlannedStep],
        perform: (Step) throws -> Void,
        onContinueError: (Step, any Error) -> Void = { _, _ in }
    ) throws {
        for planned in steps {
            do {
                try perform(planned.step)
            } catch {
                switch planned.policy {
                case .abort:
                    throw error
                case .continueAndOwe:
                    onContinueError(planned.step, error)
                }
            }
        }
    }

    /// Runs `event` through `plan` and `execute` on `executor`, including reactive follow-ups
    /// (`.askStatus` -> `.answered` -> `.retryPending`, and `.signOutOnServer` -> `.signOutConfirmed`).
    /// Both `MessagesEngine` and the property tests drive every lifecycle transition through this.
    public static func run(
        _ event: Event,
        on executor: some AccountLifecycleExecutor
    ) async throws {
        let state = await executor.lifecycleState()
        let steps = plan(state, event)
        try await execute(
            steps,
            perform: { step in
                switch step {
                case .askStatus(let ids):
                    await executor.beginStatusCheck(ids: ids)
                    var listedLive = false
                    for id in ids {
                        guard let word = await executor.askStatus(of: id) else { continue }
                        let followUpState = await executor.lifecycleState()
                        let followUp = plan(followUpState, .answered(tokenID: id, word: word))
                        if word == .live {
                            if !followUp.isEmpty {
                                await executor.noteLiveToken(id)
                                listedLive = true
                            }
                        } else {
                            await executor.clearLiveToken(id)
                        }
                        do {
                            try await execute(
                                followUp,
                                perform: { try await executor.perform($0) },
                                onContinueError: { executor.logContinueError($0, $1) }
                            )
                        } catch {
                            executor.logContinueError(step, error)
                        }
                    }
                    if event == .start, listedLive {
                        try? await run(.retryPending, on: executor)
                    }

                case .signOutOnServer(let id):
                    guard let confirmation = try await executor.signOutOnServer(id) else { return }
                    await executor.clearLiveToken(id)
                    let followUpState = await executor.lifecycleState()
                    let followUp = plan(followUpState, .signOutConfirmed(tokenID: id, word: confirmation.word))
                    do {
                        try await execute(
                            followUp,
                            perform: { try await executor.perform($0) },
                            onContinueError: { executor.logContinueError($0, $1) }
                        )
                    } catch {
                        await executor.cancelSignOutInFlight(id)
                        executor.logContinueError(step, error)
                    }

                default:
                    try await executor.perform(step)
                }
            },
            onContinueError: { executor.logContinueError($0, $1) }
        )
    }
}

/// Abstract effects driven by `AccountLifecycle.run`. Both `MessagesEngine` and the property test
/// harness implement this protocol so both execute the exact same planner and executor logic.
public protocol AccountLifecycleExecutor: Sendable {
    func lifecycleState() async -> AccountLifecycle.State
    func perform(_ step: AccountLifecycle.Step) async throws
    func beginStatusCheck(ids: [ID16]) async
    func askStatus(of id: ID16) async -> AccountLifecycle.StatusWord?
    func signOutOnServer(_ id: ID16) async throws -> AccountLifecycle.SignOutConfirmation?
    func cancelSignOutInFlight(_ id: ID16) async
    func noteLiveToken(_ id: ID16) async
    func clearLiveToken(_ id: ID16) async
    func logContinueError(_ step: AccountLifecycle.Step, _ error: any Error)
}
