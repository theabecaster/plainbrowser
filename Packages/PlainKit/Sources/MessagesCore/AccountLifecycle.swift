import Foundation

/// Pure transition planner for Messages' session, reset-proof vault, pending sign-outs, and
/// account-deletion lifecycle (docs/messages-auth.md §7.8).
///
/// One owner plans every lifecycle transition from a snapshot of durable facts (`State`) and an
/// `Event` into ordered `PlannedStep`s, each carrying a `FailurePolicy` (`.abort` or
/// `.continueAndOwe`). Unreadable facts are recorded separately from absent items so destructive
/// transitions abort before mutating anything. Every local phase executes atomically under the
/// engine's FIFO lifecycle gate, and destructive steps and network continuations carry and
/// revalidate the session token, epoch, and vault generation they were planned for. No Keychain,
/// file, network or clock call lives here.
public enum AccountLifecycle {
    /// A durable fact whose read failed when building `State` (never treated as absent).
    public enum Fact: Hashable, Sendable, CaseIterable {
        case sessionItem
        case check
        case vault
        case pendingItems
        case pendingList
        case pendingDeletes
    }

    /// Scope of an outstanding Delete Account Keychain cleanup.
    public enum DeletionScope: String, Codable, Equatable, Sendable {
        /// Recorded by Delete Account before any later session was adopted: clears device items,
        /// the check credential, the whole reset-proof vault, and the account's keys.
        case wholeVault
        /// A later session has been adopted since Delete Account was recorded: clears only the
        /// deleted account's keys and that account's own reset-proof vault entries.
        case accountOnly
    }

    /// What `.revalidateErase` and `.erase` expect to find before mutating. If the session epoch,
    /// account, session file's token id, or `.session` Keychain item changed meanwhile,
    /// revalidation aborts without destroying the newer session.
    public struct EraseExpectation: Equatable, Sendable {
        public var account: ID16?
        public var sessionItemTokenID: ID16?
        public var sessionFileTokenID: ID16?
        public var sessionEpoch: Int

        public init(
            account: ID16? = nil,
            sessionItemTokenID: ID16? = nil,
            sessionFileTokenID: ID16? = nil,
            sessionEpoch: Int = 0
        ) {
            self.account = account
            self.sessionItemTokenID = sessionItemTokenID
            self.sessionFileTokenID = sessionFileTokenID
            self.sessionEpoch = sessionEpoch
        }
    }

    /// Why a plan aborted before mutating anything.
    public enum FailureReason: Equatable, Sendable {
        case unreadableState
    }

    /// Thrown by a destructive step when revalidation at the point of mutation sees that the
    /// session epoch, token, or vault generation changed since planning.
    public enum StaleError: Error, Equatable, Sendable {
        case sessionChanged
        case vaultGenerationChanged
    }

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
        /// The token id currently held in Keychain `.session`, or nil when absent (or unreadable).
        public var sessionItemTokenID: ID16?
        /// The check credential's token id (Keychain `.endedSession`), or nil when absent (or unreadable).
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
        /// Accounts whose Delete Account (`deleteEverything`) did not finish yet, with their scope.
        public var pendingDeletes: [ID16: DeletionScope]
        /// Facts whose read failed when building this snapshot (never treated as absent).
        public var unreadable: Set<Fact>
        /// Current session epoch on the engine when this snapshot was read.
        public var sessionEpoch: Int
        /// Current vault generation on the engine when this snapshot was read.
        public var vaultGeneration: Int

        public init(
            session: Session? = nil,
            sessionItemTokenID: ID16? = nil,
            checkTokenID: ID16? = nil,
            vault: [ID16: ResetProofVault.Entry] = [:],
            pendingList: [ID16] = [],
            pendingItems: Set<ID16> = [],
            liveTokens: Set<ID16> = [],
            pendingDeletes: [ID16: DeletionScope] = [:],
            unreadable: Set<Fact> = [],
            sessionEpoch: Int = 0,
            vaultGeneration: Int = 0
        ) {
            self.session = session
            self.sessionItemTokenID = sessionItemTokenID
            self.checkTokenID = checkTokenID
            self.vault = vault
            self.pendingList = pendingList
            self.pendingItems = pendingItems
            self.liveTokens = liveTokens
            self.pendingDeletes = pendingDeletes
            self.unreadable = unreadable
            self.sessionEpoch = sessionEpoch
            self.vaultGeneration = vaultGeneration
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

    /// Raw server reply to `GET /v1/account/status` before resolving against local check state
    /// inside the lifecycle gate.
    public enum StatusReply: Equatable, Sendable {
        case live
        case sessionInvalid(accountDeleted: Bool, bareNo: Bool, word: ResetProofVault.Word)
    }

    /// Vault generation and session epoch captured when starting `.askStatus`, revalidated
    /// atomically under the gate when each network reply returns.
    public struct StatusContext: Equatable, Sendable {
        public let generation: Int
        public let epoch: Int

        public init(generation: Int, epoch: Int) {
            self.generation = generation
            self.epoch = epoch
        }
    }

    /// Server-side sign-out ticket captured atomically under the gate before releasing it for
    /// network I/O.
    public struct SignOutTicket: Equatable, Sendable {
        public let id: ID16
        public let generation: Int

        public init(id: ID16, generation: Int) {
            self.id = id
            self.generation = generation
        }
    }

    /// One lifecycle trigger.
    public enum Event: Equatable, Sendable {
        case signIn(account: ID16, tokenID: ID16)
        case signOut
        case confirmSwitch(to: ID16, tokenID: ID16)
        case deleteAccount
        /// Local erase without keeping a pending sign-out (replaces `eraseLocalNow(false)`).
        case endLocal
        /// Live session ended by a server `session_invalid` (replaces `handleSessionError`'s
        /// ended-session sequence).
        case sessionEnded(tokenID: ID16, word: ResetProofVault.Word, sessionSaved: Bool)
        case startFresh
        case start
        case retryPending
        case answered(tokenID: ID16, word: StatusWord)
        case signOutConfirmed(tokenID: ID16, word: ResetProofVault.Word?)
    }

    /// One effect the engine performs.
    public enum Step: Equatable, Sendable {
        /// Abort the transition before anything destructive runs (e.g. a required fact was unreadable).
        case fail(FailureReason)
        /// Sweep non-vault token places into the vault (`ending: true` includes a live `.session`).
        case sweep(ending: Bool)
        /// Verify the vault holds `tokenID` before destroying a place that holds it.
        case ensureHeld(ID16)
        /// Delete an ended or signed-out session's leftover `.session` item (revalidating epoch
        /// and token; checks `ensureHeld` when `requireHeld` is true).
        case deleteInvalidSession(ID16, expectedEpoch: Int, requireHeld: Bool)
        /// Turn every pending deletion into `.accountOnly` before a newer session is written.
        case scopePendingDeletes
        /// Durably record `account` as a `.wholeVault` pending deletion before erasing local state.
        case recordPendingDelete(account: ID16, expectedEpoch: Int)
        /// Revalidate that `account` has no remaining joined-key deletion note (and that the notes
        /// are readable) immediately before writing a new session.
        case checkJoinedKeyNotes(account: ID16)
        /// Write the new session token (`.session`) and session file for `account` / `tokenID`.
        case writeSession(account: ID16, tokenID: ID16, expectedEpoch: Int)
        /// Keep `tokenID` as the "Sign in again" check credential (`.endedSession`).
        case keepCheck(ID16, expectedEpoch: Int)
        /// Release the check credential (`.endedSession`) once the vault holds its token.
        case releaseCheck(expectedTokenID: ID16, expectedEpoch: Int)
        /// Drop the check credential (`.endedSession`) when nothing is left to ask.
        case dropCheck(expectedTokenID: ID16, expectedEpoch: Int)
        /// Forget every vault entry except `account`'s (and unknown-account entries).
        case forget(except: ID16, expectedEpoch: Int)
        /// Persist a pending sign-out: Keychain `.signOutToken(id)`, then `signouts.json`.
        case keepPending(ID16)
        /// Add an orphan `.signOutToken(id)` item (with no list entry) to `signouts.json`.
        case listOrphan(ID16)
        /// Ask `GET /v1/account/status` for each token id in order.
        case askStatus([ID16])
        /// Record the server's verdict for `tokenID` in `ResetProofVault` if `vaultGeneration` matches.
        case recordAnswer(ID16, ResetProofVault.Word, expectedGeneration: Int)
        /// Run the single-owner pending sign-out call for a pending token (listed or held as `.signOutToken`).
        case signOutOnServer(ID16)
        /// Delete `.signOutToken(id)`, clear leftovers, and remove `id` from `signouts.json`.
        case dropPending(ID16)
        /// Revalidate that the session epoch, account, session file token, and `.session` Keychain
        /// item still match `expected` before committing a transition (Sign Out's `.keepPending`).
        case revalidateErase(expected: EraseExpectation)
        /// Erase local Messages state, store, and device items if `expected` still matches.
        /// When `checkSessionItem` is false, revalidation checks in-memory epoch, account, and
        /// session file token without re-reading `.session` (already validated before commit).
        case erase(deleteAccountKey: Bool, expected: EraseExpectation, checkSessionItem: Bool = true)
        /// Delete Keychain items for a deleted account according to `scope`.
        case deleteEverything(account: ID16, scope: DeletionScope)
        /// Read and validate Start Fresh tokens for `account` (throws `.offline` on unresolved
        /// overflow or `.server(code: "keychain")` on an unreadable Keychain).
        case readStartFreshTokens(account: ID16)

        /// True for steps that perform network I/O outside the local lifecycle gate.
        public var isNetwork: Bool {
            switch self {
            case .askStatus, .signOutOnServer: true
            default: false
            }
        }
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
        if !state.unreadable.contains(.sessionItem), let item = state.sessionItemTokenID { return id == item }
        return id == session.tokenID
    }

    /// Resolves a raw `GET /v1/account/status` reply into a `StatusWord` using the active-check
    /// determination made atomically under the lifecycle gate.
    public static func resolveStatusWord(from reply: StatusReply, isActiveCheck: Bool) -> StatusWord {
        switch reply {
        case .live:
            return .live
        case .sessionInvalid(let accountDeleted, let bareNo, let word):
            if accountDeleted {
                return isActiveCheck ? .accountDeleted : .ended(.no)
            }
            if bareNo, word == .no {
                return isActiveCheck ? .expired : .ended(.no)
            }
            return .ended(word)
        }
    }

    /// Splits `steps` into the leading purely local steps and the remaining steps starting at the
    /// first network step (`.askStatus` or `.signOutOnServer`), if any.
    public static func splitAtNetwork(_ steps: [PlannedStep]) -> (local: [PlannedStep], rest: [PlannedStep]) {
        if let idx = steps.firstIndex(where: { $0.step.isNetwork }) {
            return (Array(steps[..<idx]), Array(steps[idx...]))
        }
        return (steps, [])
    }

    private static func effectiveDeleteScope(
        for account: ID16,
        declared: DeletionScope,
        in state: State
    ) -> DeletionScope {
        guard declared == .wholeVault else { return .accountOnly }
        if let s = state.session, s.account != account { return .accountOnly }
        return .wholeVault
    }

    private static func isWipingVault(_ state: State) -> Bool {
        guard !state.unreadable.contains(.pendingDeletes) else { return false }
        return state.pendingDeletes.contains { account, scope in
            effectiveDeleteScope(for: account, declared: scope, in: state) == .wholeVault
        }
    }

    private static func needsSweep(_ state: State) -> Bool {
        let u = state.unreadable
        if !u.contains(.sessionItem), state.session?.invalid != false,
           let id = state.sessionItemTokenID, state.vault[id] == nil
        {
            return true
        }
        if !u.contains(.check), let id = state.checkTokenID, state.vault[id] == nil {
            return true
        }
        if !u.contains(.pendingItems), state.pendingItems.contains(where: { state.vault[$0] == nil }) {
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

    /// The token id of an interrupted Sign Out whose local erase has not finished yet:
    /// `session.json` is still present, and the token currently in Keychain `.session` is listed
    /// in `pendingList` or held as a `.signOutToken` item in `pendingItems`.
    private static func interruptedSignOutTokenID(in state: State) -> ID16? {
        guard state.session != nil,
              !state.unreadable.contains(.sessionItem),
              let id = state.sessionItemTokenID
        else { return nil }
        let listed = !state.unreadable.contains(.pendingList) && state.pendingList.contains(id)
        let held = !state.unreadable.contains(.pendingItems) && state.pendingItems.contains(id)
        return (listed || held) ? id : nil
    }

    private static func eraseExpectation(for state: State) -> EraseExpectation {
        EraseExpectation(
            account: state.session?.account,
            sessionItemTokenID: state.unreadable.contains(.sessionItem) ? nil : state.sessionItemTokenID,
            sessionFileTokenID: state.session?.tokenID,
            sessionEpoch: state.sessionEpoch
        )
    }

    // MARK: Planning (pure)

    /// The clean-up a `.start` adds from durable `state` alone:
    /// - finish an interrupted Sign Out's local erase (when a session file is present and its
    ///   `.session` token is listed or held as a pending sign-out) before deleting `.session` or
    ///   signing out that token on the server;
    /// - sweep any unswept non-live token place into the vault;
    /// - delete a leftover `.session` item once no valid session exists;
    /// - finish an interrupted erase and `deleteEverything` after a Delete Account (respecting
    ///   each pending deletion's persisted scope);
    /// - release a check credential once a valid session exists (or when signed out);
    /// - list orphan pending items (`.signOutToken` items not in `pendingList`);
    /// - keep pending any live vault token that is neither the current session nor listed pending;
    /// - forget other accounts' entries once a valid session of another account is written;
    /// - sign out every pending token (listed, or independently readable as a `.signOutToken` item
    ///   when the list is unreadable) through the single owner.
    ///
    /// Steps whose required facts are unreadable in `state.unreadable` are skipped (never treating
    /// an unreadable item as absent) while independent steps still run. Independent cleanups use
    /// `.continueAndOwe`; an interrupted Sign Out's erase sequence uses `.abort` so neither the
    /// erase nor pending sign-out cleanup runs unless the token is held in the vault and local
    /// erasure succeeds.
    public static func owed(_ state: State) -> [PlannedStep] {
        var steps: [PlannedStep] = []
        let u = state.unreadable
        let wipingVault = isWipingVault(state)
        var epoch = state.sessionEpoch

        let interruptedSignOut = wipingVault ? nil : interruptedSignOutTokenID(in: state)
        let eraseInterruptedSignOut = interruptedSignOut != nil && !u.contains(.vault) && !u.contains(.check)
        let unknownIfSigningOut = !wipingVault && interruptedSignOut == nil
            && state.session != nil && !u.contains(.sessionItem) && state.sessionItemTokenID != nil
            && (u.contains(.pendingList) || u.contains(.pendingItems))

        if let signOutID = interruptedSignOut, eraseInterruptedSignOut {
            steps.append(PlannedStep(.sweep(ending: true), onFailure: .abort))
            steps.append(PlannedStep(.ensureHeld(signOutID), onFailure: .abort))
            if let check = state.checkTokenID, check != signOutID {
                steps.append(PlannedStep(.ensureHeld(check), onFailure: .abort))
            }
            steps.append(PlannedStep(
                .erase(deleteAccountKey: false, expected: eraseExpectation(for: state)),
                onFailure: .abort
            ))
            epoch += 1
        } else {
            if !wipingVault, !u.contains(.vault), needsSweep(state) {
                steps.append(PlannedStep(.sweep(ending: false), onFailure: .continueAndOwe))
            }

            if !wipingVault, interruptedSignOut == nil, !unknownIfSigningOut,
               !u.contains(.sessionItem), state.session?.invalid != false, let id = state.sessionItemTokenID
            {
                steps.append(PlannedStep(
                    .deleteInvalidSession(id, expectedEpoch: epoch, requireHeld: true),
                    onFailure: .continueAndOwe
                ))
            }
        }

        if !u.contains(.pendingDeletes) {
            if let s = state.session, state.pendingDeletes[s.account] == .wholeVault {
                steps.append(PlannedStep(
                    .erase(deleteAccountKey: true, expected: eraseExpectation(for: state)),
                    onFailure: .continueAndOwe
                ))
                epoch += 1
            }
            for account in state.pendingDeletes.keys.sorted() {
                guard let declared = state.pendingDeletes[account] else { continue }
                let scope = effectiveDeleteScope(for: account, declared: declared, in: state)
                steps.append(PlannedStep(.deleteEverything(account: account, scope: scope), onFailure: .continueAndOwe))
            }
        }

        if !wipingVault, !u.contains(.check), let check = state.checkTokenID,
           state.session?.invalid != true || eraseInterruptedSignOut
        {
            steps.append(PlannedStep(
                .releaseCheck(expectedTokenID: check, expectedEpoch: epoch),
                onFailure: .continueAndOwe
            ))
        }

        let listed: Set<ID16> = u.contains(.pendingList) ? [] : Set(state.pendingList)
        let orphans: [ID16] = (u.contains(.pendingList) || u.contains(.pendingItems))
            ? []
            : state.pendingItems.subtracting(listed).sorted()
        for id in orphans {
            steps.append(PlannedStep(.listOrphan(id), onFailure: .continueAndOwe))
        }

        // Persist any live unlisted vault tokens before forgetting other accounts' vault entries,
        // so an unkept live sign-out reaches `.signOutToken` before `.forget` removes its vault entry.
        let listedAfterOrphans = listed.union(orphans)
        let liveUnlisted: [ID16] = (u.contains(.vault) || u.contains(.pendingList) || u.contains(.pendingItems) || u.contains(.sessionItem))
            ? []
            : liveUnlistedTokens(in: state, excluding: listedAfterOrphans)
        for id in liveUnlisted {
            steps.append(PlannedStep(.keepPending(id), onFailure: .continueAndOwe))
        }

        if !wipingVault, interruptedSignOut == nil, !u.contains(.sessionItem), !u.contains(.vault), !u.contains(.pendingList), !u.contains(.pendingItems),
           let s = state.session, !s.invalid, s.fileNamesSessionItem,
           state.vault.values.contains(where: { $0.account != s.account && $0.account != ResetProofVault.unknownAccount })
        {
            steps.append(PlannedStep(.forget(except: s.account, expectedEpoch: epoch), onFailure: .continueAndOwe))
        }

        let pendingSources: [ID16] = if !u.contains(.pendingList) {
            state.pendingList + orphans + liveUnlisted
        } else if !u.contains(.pendingItems) {
            state.pendingItems.sorted()
        } else {
            []
        }
        var toSignOut: [ID16] = []
        var seen: Set<ID16> = []
        for id in pendingSources where seen.insert(id).inserted {
            if id == interruptedSignOut, !eraseInterruptedSignOut { continue }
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
            let required: Set<Fact> = [.sessionItem, .check, .vault]
            guard state.unreadable.isDisjoint(with: required) else {
                return [PlannedStep(.fail(.unreadableState), onFailure: .abort)]
            }
            var steps: [PlannedStep] = [PlannedStep(.sweep(ending: true), onFailure: .abort)]
            if let id = state.sessionItemTokenID {
                steps.append(PlannedStep(.ensureHeld(id), onFailure: .abort))
            }
            if let check = state.checkTokenID, check != state.sessionItemTokenID {
                steps.append(PlannedStep(.ensureHeld(check), onFailure: .abort))
            }
            let expected = eraseExpectation(for: state)
            steps.append(PlannedStep(.revalidateErase(expected: expected), onFailure: .abort))
            let hasPendingCommit: Bool
            if let s = state.session, !s.invalid, let id = state.sessionItemTokenID {
                steps.append(PlannedStep(.keepPending(id), onFailure: .abort))
                hasPendingCommit = true
            } else {
                hasPendingCommit = false
            }
            steps.append(PlannedStep(
                .erase(deleteAccountKey: false, expected: expected, checkSessionItem: false),
                onFailure: hasPendingCommit ? .continueAndOwe : .abort
            ))
            if let check = state.checkTokenID {
                steps.append(PlannedStep(
                    .releaseCheck(expectedTokenID: check, expectedEpoch: state.sessionEpoch + 1),
                    onFailure: .continueAndOwe
                ))
            }
            return steps

        case .endLocal:
            let required: Set<Fact> = [.sessionItem, .check, .vault]
            guard state.unreadable.isDisjoint(with: required) else {
                return [PlannedStep(.fail(.unreadableState), onFailure: .abort)]
            }
            var steps: [PlannedStep] = [PlannedStep(.sweep(ending: true), onFailure: .abort)]
            if let id = state.sessionItemTokenID {
                steps.append(PlannedStep(.ensureHeld(id), onFailure: .abort))
            }
            if let check = state.checkTokenID, check != state.sessionItemTokenID {
                steps.append(PlannedStep(.ensureHeld(check), onFailure: .abort))
            }
            steps.append(PlannedStep(
                .erase(deleteAccountKey: false, expected: eraseExpectation(for: state)),
                onFailure: .abort
            ))
            if let check = state.checkTokenID {
                steps.append(PlannedStep(
                    .releaseCheck(expectedTokenID: check, expectedEpoch: state.sessionEpoch + 1),
                    onFailure: .continueAndOwe
                ))
            }
            return steps

        case .sessionEnded(let tokenID, let word, let sessionSaved):
            let required: Set<Fact> = [.sessionItem, .check, .vault]
            guard state.unreadable.isDisjoint(with: required) else {
                return [PlannedStep(.fail(.unreadableState), onFailure: .abort)]
            }
            var steps: [PlannedStep] = [
                PlannedStep(.sweep(ending: false), onFailure: .continueAndOwe),
                PlannedStep(.keepCheck(tokenID, expectedEpoch: state.sessionEpoch), onFailure: .continueAndOwe),
                PlannedStep(.recordAnswer(tokenID, word, expectedGeneration: state.vaultGeneration), onFailure: .abort),
            ]
            if sessionSaved {
                steps.append(PlannedStep(
                    .deleteInvalidSession(tokenID, expectedEpoch: state.sessionEpoch, requireHeld: false),
                    onFailure: .continueAndOwe
                ))
            }
            return steps

        case .deleteAccount:
            guard let s = state.session else { return [] }
            guard !state.unreadable.contains(.pendingDeletes) else {
                return [PlannedStep(.fail(.unreadableState), onFailure: .abort)]
            }
            return [
                PlannedStep(.recordPendingDelete(account: s.account, expectedEpoch: state.sessionEpoch), onFailure: .abort),
                PlannedStep(.erase(deleteAccountKey: true, expected: eraseExpectation(for: state)), onFailure: .abort),
                PlannedStep(.deleteEverything(account: s.account, scope: .wholeVault), onFailure: .continueAndOwe),
            ]

        case .startFresh:
            guard let s = state.session, !s.invalid else { return [] }
            guard !state.unreadable.contains(.vault) else {
                return [PlannedStep(.fail(.unreadableState), onFailure: .abort)]
            }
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
            let u = state.unreadable
            let wipingVault = isWipingVault(state)
            guard !wipingVault else { return steps }

            let interruptedSignOut = interruptedSignOutTokenID(in: state)
            let eraseInterruptedSignOut = interruptedSignOut != nil && !u.contains(.vault) && !u.contains(.check)
            let listed: Set<ID16> = u.contains(.pendingList) ? [] : Set(state.pendingList)
            let orphans: Set<ID16> = (u.contains(.pendingList) || u.contains(.pendingItems))
                ? []
                : state.pendingItems.subtracting(listed)
            let liveUnlisted: Set<ID16> = (u.contains(.vault) || u.contains(.pendingList) || u.contains(.pendingItems) || u.contains(.sessionItem))
                ? []
                : Set(liveUnlistedTokens(in: state, excluding: listed.union(orphans)))
            // Tokens that `owed`'s `.signOutOnServer` will contact on the server (those with or
            // receiving a `.signOutToken` item); a listed id with no item (T8) drops locally and
            // still needs its status asked in the vault.
            var signingOutOnServer: Set<ID16> = if u.contains(.pendingList) {
                u.contains(.pendingItems) ? [] : state.pendingItems
            } else if u.contains(.pendingItems) {
                listed
            } else {
                listed.intersection(state.pendingItems).union(orphans).union(liveUnlisted)
            }
            if let signOutID = interruptedSignOut, !eraseInterruptedSignOut {
                signingOutOnServer.remove(signOutID)
            }
            let keptAccount: ID16? = if interruptedSignOut == nil, !u.contains(.sessionItem), !u.contains(.vault), !u.contains(.pendingList), !u.contains(.pendingItems),
                                        let s = state.session, !s.invalid, s.fileNamesSessionItem
            {
                s.account
            } else {
                nil
            }

            var toAskIDs: [ID16] = []
            var proofIDs: [ID16] = []
            var extraIDs: [ID16] = []
            if !u.contains(.vault) {
                for (id, entry) in state.vault {
                    if signingOutOnServer.contains(id) { continue }
                    if let keptAccount, entry.account != keptAccount, entry.account != ResetProofVault.unknownAccount { continue }
                    if entry.kind == .toAsk { toAskIDs.append(id) } else { proofIDs.append(id) }
                }
            }
            let known = Set(toAskIDs).union(proofIDs)
            if !u.contains(.sessionItem), (state.session?.invalid != false || eraseInterruptedSignOut), let id = state.sessionItemTokenID,
               !known.contains(id), !signingOutOnServer.contains(id)
            {
                extraIDs.append(id)
            }
            if !u.contains(.check), let id = state.checkTokenID,
               !known.contains(id), !extraIDs.contains(id), !signingOutOnServer.contains(id)
            {
                extraIDs.append(id)
            }
            let ask = toAskIDs.sorted() + extraIDs.sorted() + proofIDs.sorted()
            if !ask.isEmpty {
                steps.append(PlannedStep(.askStatus(ask), onFailure: .continueAndOwe))
            }
            return steps

        case .retryPending:
            let u = state.unreadable
            let listed: Set<ID16> = u.contains(.pendingList) ? [] : Set(state.pendingList)
            let orphans: [ID16] = (u.contains(.pendingList) || u.contains(.pendingItems))
                ? []
                : state.pendingItems.subtracting(listed).sorted()
            let sources: [ID16] = if !u.contains(.pendingList) {
                state.pendingList + orphans
            } else if !u.contains(.pendingItems) {
                state.pendingItems.sorted()
            } else {
                []
            }
            var toSignOut: [ID16] = []
            var seen: Set<ID16> = []
            for id in sources where seen.insert(id).inserted {
                toSignOut.append(id)
            }
            guard !toSignOut.isEmpty else { return [] }
            var steps: [PlannedStep] = [PlannedStep(.sweep(ending: false), onFailure: .abort)]
            for id in orphans {
                steps.append(PlannedStep(.listOrphan(id), onFailure: .continueAndOwe))
            }
            for id in toSignOut {
                steps.append(PlannedStep(.signOutOnServer(id), onFailure: .continueAndOwe))
            }
            return steps

        case .answered(let id, let word):
            switch word {
            case .live:
                let required: Set<Fact> = [.vault, .pendingItems, .sessionItem]
                guard state.unreadable.isDisjoint(with: required),
                      state.vault[id] != nil,
                      !isCurrentSession(id, in: state)
                else { return [] }
                let listUnreadable = state.unreadable.contains(.pendingList)
                if !listUnreadable, state.pendingList.contains(id) { return [] }
                if state.pendingItems.contains(id) {
                    guard !listUnreadable else { return [] }
                    return [PlannedStep(.listOrphan(id), onFailure: .continueAndOwe)]
                }
                return [PlannedStep(.keepPending(id), onFailure: .continueAndOwe)]

            case .accountDeleted:
                if state.session?.invalid == true {
                    guard !state.unreadable.contains(.check) else { return [] }
                    if state.checkTokenID == id, let session = state.session {
                        if session.tokenID == nil || session.tokenID == id {
                            guard !state.unreadable.contains(.pendingDeletes) else {
                                return [PlannedStep(.fail(.unreadableState), onFailure: .abort)]
                            }
                            return [
                                PlannedStep(.recordPendingDelete(account: session.account, expectedEpoch: state.sessionEpoch), onFailure: .abort),
                                PlannedStep(.erase(deleteAccountKey: true, expected: eraseExpectation(for: state)), onFailure: .abort),
                                PlannedStep(.deleteEverything(account: session.account, scope: .wholeVault), onFailure: .continueAndOwe),
                            ]
                        }
                        return [
                            PlannedStep(.recordAnswer(id, .no, expectedGeneration: state.vaultGeneration), onFailure: .abort),
                            PlannedStep(.dropCheck(expectedTokenID: id, expectedEpoch: state.sessionEpoch), onFailure: .continueAndOwe),
                        ]
                    }
                }
                guard !state.unreadable.contains(.vault), state.vault[id] != nil else { return [] }
                return [PlannedStep(.recordAnswer(id, .no, expectedGeneration: state.vaultGeneration), onFailure: .continueAndOwe)]

            case .expired:
                if state.session?.invalid == true, state.unreadable.contains(.check) { return [] }
                let isActiveCheck = state.session?.invalid == true && state.checkTokenID == id
                if !isActiveCheck, state.unreadable.contains(.vault) { return [] }
                guard isActiveCheck || state.vault[id] != nil else { return [] }
                if isActiveCheck {
                    return [
                        PlannedStep(.recordAnswer(id, .no, expectedGeneration: state.vaultGeneration), onFailure: .abort),
                        PlannedStep(.dropCheck(expectedTokenID: id, expectedEpoch: state.sessionEpoch), onFailure: .continueAndOwe),
                    ]
                }
                return [PlannedStep(.recordAnswer(id, .no, expectedGeneration: state.vaultGeneration), onFailure: .continueAndOwe)]

            case .ended(let vaultWord):
                if state.session?.invalid == true, state.unreadable.contains(.check) { return [] }
                let isActiveCheck = state.session?.invalid == true && state.checkTokenID == id
                if !isActiveCheck, state.unreadable.contains(.vault) { return [] }
                guard isActiveCheck || state.vault[id] != nil else { return [] }
                return [PlannedStep(.recordAnswer(id, vaultWord, expectedGeneration: state.vaultGeneration), onFailure: .continueAndOwe)]
            }

        case .signOutConfirmed(let id, let word):
            var steps: [PlannedStep] = []
            if state.session != nil {
                guard !state.unreadable.contains(.sessionItem) else {
                    return [PlannedStep(.fail(.unreadableState), onFailure: .abort)]
                }
                if state.sessionItemTokenID == id {
                    guard !state.unreadable.contains(.vault), !state.unreadable.contains(.check) else {
                        return [PlannedStep(.fail(.unreadableState), onFailure: .abort)]
                    }
                    steps.append(PlannedStep(.sweep(ending: true), onFailure: .abort))
                    steps.append(PlannedStep(.ensureHeld(id), onFailure: .abort))
                    if let check = state.checkTokenID, check != id {
                        steps.append(PlannedStep(.ensureHeld(check), onFailure: .abort))
                    }
                    steps.append(PlannedStep(
                        .erase(deleteAccountKey: false, expected: eraseExpectation(for: state)),
                        onFailure: .abort
                    ))
                    if let check = state.checkTokenID {
                        steps.append(PlannedStep(
                            .releaseCheck(expectedTokenID: check, expectedEpoch: state.sessionEpoch + 1),
                            onFailure: .continueAndOwe
                        ))
                    }
                }
            }
            if let word {
                guard !state.unreadable.contains(.vault) else {
                    return [PlannedStep(.fail(.unreadableState), onFailure: .abort)]
                }
                steps.append(PlannedStep(.recordAnswer(id, word, expectedGeneration: state.vaultGeneration), onFailure: .abort))
            }
            steps.append(PlannedStep(.dropPending(id), onFailure: .continueAndOwe))
            return steps
        }
    }

    private static func planSessionAdoption(
        _ state: State, account: ID16, tokenID: ID16, eraseOldAccount: Bool
    ) -> [PlannedStep] {
        let required: Set<Fact> = [.sessionItem, .check, .vault, .pendingItems, .pendingDeletes]
        guard state.unreadable.isDisjoint(with: required) else {
            return [PlannedStep(.fail(.unreadableState), onFailure: .abort)]
        }
        let interruptedSignOut = interruptedSignOutTokenID(in: state)
        let listUnreadable = state.unreadable.contains(.pendingList)
        // An unreadable pending list only blocks adoption when it could decide whether a leftover
        // session on disk is an interrupted Sign Out that must be erased first.
        let pendingListDecidesErase = listUnreadable
            && interruptedSignOut == nil
            && state.session != nil
            && state.sessionItemTokenID != nil
        guard !pendingListDecidesErase else {
            return [PlannedStep(.fail(.unreadableState), onFailure: .abort)]
        }
        var steps: [PlannedStep] = [PlannedStep(.sweep(ending: true), onFailure: .abort)]
        if let old = state.sessionItemTokenID, old != tokenID || interruptedSignOut != nil {
            steps.append(PlannedStep(.ensureHeld(old), onFailure: .abort))
        }
        if let check = state.checkTokenID, check != state.sessionItemTokenID {
            steps.append(PlannedStep(.ensureHeld(check), onFailure: .abort))
        }
        if state.pendingDeletes.values.contains(.wholeVault) {
            steps.append(PlannedStep(.scopePendingDeletes, onFailure: .abort))
        }
        var epoch = state.sessionEpoch
        // Finish either an account switch's old-account erase or a recognized interrupted Sign Out
        // before `.writeSession`, so old local history and `session.json` never survive adoption.
        if eraseOldAccount || interruptedSignOut != nil {
            steps.append(PlannedStep(
                .erase(deleteAccountKey: false, expected: eraseExpectation(for: state)),
                onFailure: .abort
            ))
            epoch += 1
        }
        steps.append(PlannedStep(.checkJoinedKeyNotes(account: account), onFailure: .abort))
        steps.append(PlannedStep(.writeSession(account: account, tokenID: tokenID, expectedEpoch: epoch), onFailure: .abort))
        epoch += 1
        if let check = state.checkTokenID {
            steps.append(PlannedStep(
                .releaseCheck(expectedTokenID: check, expectedEpoch: epoch),
                onFailure: .continueAndOwe
            ))
        }
        // Any live unlisted vault token (e.g. an earlier Sign Out whose `.keepPending` failed) is
        // copied to `.signOutToken` before `.forget(except:)` deletes other accounts' vault entries.
        let listed: Set<ID16> = listUnreadable ? [] : Set(state.pendingList)
        for id in liveUnlistedTokens(in: state, excluding: listed) where id != tokenID {
            if state.pendingItems.contains(id) {
                if !listUnreadable {
                    steps.append(PlannedStep(.listOrphan(id), onFailure: .continueAndOwe))
                }
            } else {
                steps.append(PlannedStep(.keepPending(id), onFailure: .continueAndOwe))
            }
        }
        steps.append(PlannedStep(.forget(except: account, expectedEpoch: epoch), onFailure: .continueAndOwe))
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

    /// Synchronous variant of `execute`, for purely local plans and atomic actor turns that must
    /// run with no suspension point.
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

    /// Plans `event` from `state`, executes the leading purely local steps synchronously, and
    /// returns the remaining steps starting at the first network step (if any).
    public static func executeLocalPrefix(
        state: State,
        event: Event,
        perform: (Step) throws -> Void,
        onContinueError: (Step, any Error) -> Void = { _, _ in }
    ) throws -> [PlannedStep] {
        let steps = plan(state, event)
        let (local, rest) = splitAtNetwork(steps)
        try executeSync(local, perform: perform, onContinueError: onContinueError)
        return rest
    }

    /// Shared synchronous follow-up runner for `.answered`, invoked inside the executor's atomic
    /// local turn after a status network reply returns. Returns true if a live unlisted token was
    /// newly noted (so `.start` runs `.retryPending`).
    @discardableResult
    public static func runAnsweredSync(
        id: ID16,
        word: StatusWord,
        state: State,
        noteLiveToken: (ID16) -> Void,
        clearLiveToken: (ID16) -> Void,
        perform: (Step) throws -> Void,
        onContinueError: (Step, any Error) -> Void
    ) -> Bool {
        let followUp = plan(state, .answered(tokenID: id, word: word))
        var listedLive = false
        if word == .live {
            if !followUp.isEmpty {
                noteLiveToken(id)
                listedLive = true
            }
        } else {
            clearLiveToken(id)
        }
        do {
            try executeSync(followUp, perform: perform, onContinueError: onContinueError)
        } catch {
            onContinueError(.askStatus([id]), error)
        }
        return listedLive
    }

    /// Shared synchronous follow-up runner for `.signOutConfirmed`, invoked inside the executor's
    /// atomic local turn after a pending sign-out call confirms on the server.
    public static func runSignOutConfirmedSync(
        id: ID16,
        word: ResetProofVault.Word?,
        state: State,
        clearLiveToken: (ID16) -> Void,
        cancelSignOutInFlight: (ID16) -> Void,
        perform: (Step) throws -> Void,
        onContinueError: (Step, any Error) -> Void
    ) {
        clearLiveToken(id)
        let followUp = plan(state, .signOutConfirmed(tokenID: id, word: word))
        do {
            try executeSync(followUp, perform: perform, onContinueError: onContinueError)
        } catch {
            cancelSignOutInFlight(id)
            onContinueError(.signOutOnServer(id), error)
        }
    }

    /// Runs `event` through `plan` and `execute` on `executor`, keeping every local phase atomic
    /// under the executor's FIFO lifecycle gate and releasing the gate only around network I/O
    /// (`.askStatus` -> `.answered` -> `.retryPending`, and `.signOutOnServer` -> `.signOutConfirmed`).
    /// Both `MessagesEngine` and the property tests drive every lifecycle transition through this.
    public static func run(
        _ event: Event,
        on executor: some AccountLifecycleExecutor
    ) async throws {
        var remaining = try await executor.runLocalPrefix(for: event)
        while !remaining.isEmpty {
            let planned = remaining.removeFirst()
            switch planned.step {
            case .askStatus(let ids):
                let context = await executor.beginStatusCheck(ids: ids)
                var listedLive = false
                for id in ids {
                    guard let reply = await executor.fetchStatus(of: id, context: context) else { continue }
                    if await executor.finishStatusCheck(id: id, reply: reply, context: context) {
                        listedLive = true
                    }
                }
                if event == .start, listedLive {
                    try? await run(.retryPending, on: executor)
                }

            case .signOutOnServer(let id):
                let ticket: SignOutTicket?
                do {
                    ticket = try await executor.prepareSignOutOnServer(id)
                } catch {
                    switch planned.policy {
                    case .abort:
                        throw error
                    case .continueAndOwe:
                        executor.logContinueError(planned.step, error)
                        continue
                    }
                }
                guard let ticket else { continue }
                let confirmation = await executor.performSignOutOnServer(ticket)
                await executor.finishSignOutOnServer(ticket: ticket, confirmation: confirmation)

            default:
                var localTail = [planned]
                while let next = remaining.first, !next.step.isNetwork {
                    localTail.append(remaining.removeFirst())
                }
                try await executor.runLocalSteps(localTail)
            }
        }
    }
}

/// Abstract effects driven by `AccountLifecycle.run`. Both `MessagesEngine` and the property test
/// harness implement this protocol so both execute the exact same planner and executor logic, with
/// every local phase running atomically under the executor's FIFO gate and network calls running
/// outside the gate with generation/epoch revalidation on return.
public protocol AccountLifecycleExecutor: Sendable {
    func runLocalPrefix(for event: AccountLifecycle.Event) async throws -> [AccountLifecycle.PlannedStep]
    func runLocalSteps(_ steps: [AccountLifecycle.PlannedStep]) async throws
    func beginStatusCheck(ids: [ID16]) async -> AccountLifecycle.StatusContext
    func fetchStatus(of id: ID16, context: AccountLifecycle.StatusContext) async -> AccountLifecycle.StatusReply?
    func finishStatusCheck(id: ID16, reply: AccountLifecycle.StatusReply, context: AccountLifecycle.StatusContext) async -> Bool
    func prepareSignOutOnServer(_ id: ID16) async throws -> AccountLifecycle.SignOutTicket?
    func performSignOutOnServer(_ ticket: AccountLifecycle.SignOutTicket) async -> AccountLifecycle.SignOutConfirmation?
    func finishSignOutOnServer(ticket: AccountLifecycle.SignOutTicket, confirmation: AccountLifecycle.SignOutConfirmation?) async
    func logContinueError(_ step: AccountLifecycle.Step, _ error: any Error)
}
