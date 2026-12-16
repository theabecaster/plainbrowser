import Foundation
import MessagesCore
import PlainSQLite

// Production `CountdownFactsSource` over `MessagesEngine`, `CountdownLocalStore`,
// `CountdownAccountEffectsStore`, and `CountdownNSEFiles` (l2-design-plan §1, §5.2, §5.4; L3c
// NSE marks; lead rulings 2026-12-13). All SQLite and file I/O runs off the main thread.
// `nseMark` is populated from the App Group NSE mark directory once per snapshot build. Zero
// output calls (V5).

/// Engine-backed facts source consumed by `CountdownEffectsRunner`.
public final class EngineCountdownFacts: CountdownFactsSource, Sendable {
    private final class HookBox: @unchecked Sendable {
        private let lock = NSLock()
        #if DEBUG
        private var beforeJournalDrainHook: (@Sendable (CountdownJournalEntry) async -> Void)?
        private var beforeEffectsStoreWriteHook: (@Sendable () async -> Void)?
        private var beforeJournalAppendHook: (@Sendable (String, CountdownOpOwnership?) async -> Void)?
        #endif
        private var hiddenKeys: Set<String> = []

        #if DEBUG
        func getBeforeJournalDrainHook() -> (@Sendable (CountdownJournalEntry) async -> Void)? {
            lock.lock(); defer { lock.unlock() }
            return beforeJournalDrainHook
        }

        func setBeforeJournalDrainHook(_ hook: (@Sendable (CountdownJournalEntry) async -> Void)?) {
            lock.lock(); defer { lock.unlock() }
            beforeJournalDrainHook = hook
        }

        func getBeforeEffectsStoreWriteHook() -> (@Sendable () async -> Void)? {
            lock.lock(); defer { lock.unlock() }
            return beforeEffectsStoreWriteHook
        }

        func setBeforeEffectsStoreWriteHook(_ hook: (@Sendable () async -> Void)?) {
            lock.lock(); defer { lock.unlock() }
            beforeEffectsStoreWriteHook = hook
        }

        func getBeforeJournalAppendHook() -> (@Sendable (String, CountdownOpOwnership?) async -> Void)? {
            lock.lock(); defer { lock.unlock() }
            return beforeJournalAppendHook
        }

        func setBeforeJournalAppendHook(_ hook: (@Sendable (String, CountdownOpOwnership?) async -> Void)?) {
            lock.lock(); defer { lock.unlock() }
            beforeJournalAppendHook = hook
        }
        #endif

        func isHidden(for key: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return hiddenKeys.contains(key)
        }

        func replaceHidden(from foldsByKey: [String: CountdownFoldSnapshot]) {
            lock.lock(); defer { lock.unlock() }
            hiddenKeys = Set(foldsByKey.compactMap { $0.value.isHidden ? $0.key : nil })
        }

        func clearHidden() {
            lock.lock(); defer { lock.unlock() }
            hiddenKeys.removeAll()
        }
    }

    private let engine: MessagesEngine
    private let effectsStore: CountdownAccountEffectsStore
    private let intakeJournal: CountdownIntakeJournal?
    private let fallbackJournal: CountdownIntakeJournal
    private let nseFiles: (any CountdownNSEFilesLike)?
    private let clock: any CountdownClockLike
    private let ensureTagSecret: Bool
    private let tapReadTimeoutSeconds: TimeInterval
    private let foregroundProvider: (@Sendable () async -> Bool)?
    private let openConversationProvider: (@Sendable () async -> String?)?
    private let hooks = HookBox()

    #if DEBUG
    /// Test-only hook invoked immediately before `engine.drainCountdownJournalEntry(...)`.
    func setBeforeJournalDrainHook(_ hook: (@Sendable (CountdownJournalEntry) async -> Void)?) {
        hooks.setBeforeJournalDrainHook(hook)
    }

    /// Test-only hook invoked in `saveLocalState` after SQLite write and before `effectsStore` write.
    func setBeforeEffectsStoreWriteHook(_ hook: (@Sendable () async -> Void)?) {
        hooks.setBeforeEffectsStoreWriteHook(hook)
    }

    /// Test-only hook invoked in `appendJournalTap` after runner ownership verification and
    /// floor sync, right before acquiring `journal.lock` (F7 pin).
    func setBeforeJournalAppendHook(_ hook: (@Sendable (String, CountdownOpOwnership?) async -> Void)?) {
        hooks.setBeforeJournalAppendHook(hook)
    }
    #endif

    init(
        engine: MessagesEngine,
        effectsStore: CountdownAccountEffectsStore? = nil,
        intakeJournal: CountdownIntakeJournal? = nil,
        nseFiles: (any CountdownNSEFilesLike)? = nil,
        clock: (any CountdownClockLike)? = nil,
        ensureTagSecret: Bool = true,
        tapReadTimeoutSeconds: TimeInterval = CountdownChoices.tapReadTimeoutSeconds,
        isForeground: (@Sendable () async -> Bool)? = nil,
        openConversationID: (@Sendable () async -> String?)? = nil
    ) {
        self.engine = engine
        self.effectsStore = effectsStore ?? engine.countdownEffectsStore
        self.intakeJournal = intakeJournal
        let defaultDir = engine.config.countdownJournalDirectory
            ?? engine.config.directory?.appending(path: "countdowns", directoryHint: .isDirectory)
            ?? FileManager.default.temporaryDirectory.appending(path: "plain-cd-journal-\(UUID().uuidString)", directoryHint: .isDirectory)
        self.fallbackJournal = CountdownIntakeJournal(directory: defaultDir)
        self.nseFiles = nseFiles
        self.clock = clock ?? SystemCountdownClock(serverTime: engine.config.serverTime)
        self.ensureTagSecret = ensureTagSecret
        self.tapReadTimeoutSeconds = tapReadTimeoutSeconds
        self.foregroundProvider = isForeground
        self.openConversationProvider = openConversationID
    }

    /// Creates an engine-backed facts source for a live `MessagesService`, or `nil` when the
    /// service is backed by preview fixtures.
    @MainActor
    public convenience init?(
        service: MessagesService,
        effectsStore: CountdownAccountEffectsStore? = nil,
        intakeJournal: CountdownIntakeJournal? = nil,
        nseFiles: (any CountdownNSEFilesLike)? = nil,
        clock: (any CountdownClockLike)? = nil,
        ensureTagSecret: Bool = true,
        tapReadTimeoutSeconds: TimeInterval = CountdownChoices.tapReadTimeoutSeconds,
        isForeground: (@Sendable () async -> Bool)? = nil,
        openConversationID: (@Sendable () async -> String?)? = nil
    ) {
        guard let engine = service.backend as? MessagesEngine else { return nil }
        self.init(
            engine: engine,
            effectsStore: effectsStore,
            intakeJournal: intakeJournal,
            nseFiles: nseFiles,
            clock: clock,
            ensureTagSecret: ensureTagSecret,
            tapReadTimeoutSeconds: tapReadTimeoutSeconds,
            isForeground: isForeground,
            openConversationID: openConversationID
        )
    }

    public func snapshot() async -> CountdownFactsSnapshot {
        let engineCtx = await engine.countdownEffectsContext(ensureTagSecret: ensureTagSecret)
        let isForeground: Bool
        if let provider = foregroundProvider {
            isForeground = await provider()
        } else {
            isForeground = engineCtx.isActive
        }
        let openConversationID: String?
        if let provider = openConversationProvider {
            openConversationID = await provider()
        } else {
            openConversationID = engineCtx.visibleConversationID
        }

        // Fail closed to "no account" when signed out or when `.countdownTagKey` is unreadable,
        // preserving `.signedOut` vs `.unavailable` in `accountIdentity` so Keychain read failures
        // never trigger an orphan journal sweep (F6).
        guard let accountTag = engineCtx.signedInAccountTag,
              !accountTag.isEmpty,
              let store = engineCtx.store,
              let ownAccount = engineCtx.ownAccount
        else {
            hooks.clearHidden()
            let signOutOpen = await effectsStore.openSignOutAccountTag(preferred: nil)
            return CountdownFactsSnapshot(
                signedInAccountTag: nil,
                signOutOpenForAccountTag: signOutOpen,
                isForeground: isForeground,
                readLc: -1,
                fullReadLc: -1,
                nextLc: CountdownChoices.initialLc,
                openConversationID: openConversationID,
                foldsByKey: [:],
                localByKey: [:],
                leftKeys: [],
                sessionEpoch: engineCtx.sessionEpoch,
                accountIdentity: engineCtx.accountIdentity
            )
        }

        let sampledServerNow = clock.sampledServerNowMs()
        let wallNowMs = clock.wallNowMs()
        let currentBoot = clock.bootSession
        let ownDevice = engineCtx.ownDevice
        let journal = await resolvedIntakeJournal()
        let journalSnapshot = try? await journal.snapshot(for: accountTag)
        let journalEntries = journalSnapshot?.entries ?? []
        let nseMarkedKeys: Set<String>
        if let nseFiles {
            nseMarkedKeys = await CountdownNSEFiles.offMain {
                nseFiles.markedKeys(accountTag: accountTag)
            }
        } else {
            nseMarkedKeys = []
        }

        let rawStoreResult = try? await store.read { db -> StoreReadResult in
            try Self.readStoreSnapshot(
                ownAccount: ownAccount,
                ownDevice: ownDevice,
                accountTag: accountTag,
                markedKeys: nseMarkedKeys,
                journalEntries: journalEntries,
                sampledServerNow: sampledServerNow,
                wallNowMs: wallNowMs,
                in: db
            )
        }
        let storeReadFailed = rawStoreResult == nil
        let storeResult = rawStoreResult ?? StoreReadResult()
        hooks.replaceHidden(from: storeResult.foldsByKey)
        // Each countdown's sender photo, the one the chat shows (a group's own photo is never a
        // person's: its key is not an account id).
        var foldsByKey = storeResult.foldsByKey
        for (key, fold) in foldsByKey {
            if let file = engineCtx.photos[fold.senderAccountID.lowercased()] {
                foldsByKey[key]?.senderPhoto = CountdownPhotoRef(id: file.id, source: file.url.path)
            }
        }
        if !storeResult.shortLabelRequests.isEmpty {
            await engine.requestCountdownShortLabels(storeResult.shortLabelRequests)
        }

        if let sampledServerNow, storeResult.hasUnstampedKnown || storeResult.hasExpiredKnown {
            try? await CountdownLocalStore.stampAndPruneKnown(nowMs: sampledServerNow, in: store)
        }
        let effectsNowMs = sampledServerNow ?? wallNowMs
        let effectsGen = await effectsStore.currentGeneration(for: accountTag)
        let accountEffects = await effectsStore.entry(for: accountTag, nowMs: effectsNowMs)
        let signOutOpen = await effectsStore.openSignOutAccountTag(preferred: accountTag)

        let durableLocalRowKeys: Set<String>? = rawStoreResult.map { Set($0.localByKey.keys) }
        var mergedLocal = storeResult.localByKey
        for key in accountEffects.consumed.keys {
            var local = mergedLocal[key] ?? CountdownLocalState()
            local.rem = .consumed
            mergedLocal[key] = local
        }
        for (key, record) in accountEffects.goneBoot where record.boot == currentBoot {
            var local = mergedLocal[key] ?? CountdownLocalState()
            local.goneBoot = record.boot
            mergedLocal[key] = local
        }
        for key in nseMarkedKeys {
            var local = mergedLocal[key] ?? CountdownLocalState()
            local.nseMark = true
            mergedLocal[key] = local
        }

        let resolvedNextLc = max(
            storeResult.dbNextLcFloor,
            engineCtx.nextLc,
            journalSnapshot?.nextLc ?? CountdownChoices.initialLc,
            CountdownChoices.initialLc
        )
        journal.raiseLcFloor(to: resolvedNextLc, for: accountTag)

        let pendingCantRemovals: [CountdownPendingCantRemoval] = journalEntries.compactMap { entry in
            guard !entry.lost, case .tap(let tap) = entry.kind, let removal = tap.cantReminderRemoval else {
                return nil
            }
            return CountdownPendingCantRemoval(key: tap.key, lc: entry.lc, removal: removal)
        }

        var snapshot = CountdownFactsSnapshot(
            signedInAccountTag: accountTag,
            signOutOpenForAccountTag: signOutOpen,
            isForeground: isForeground,
            readLc: storeResult.meta.readLc,
            fullReadLc: storeResult.meta.fullReadLc,
            nextLc: resolvedNextLc,
            openConversationID: openConversationID,
            foldsByKey: foldsByKey,
            localByKey: mergedLocal,
            leftKeys: storeResult.leftKeys,
            deletedKeys: storeResult.deletedKeys,
            deletedConversationIDs: storeResult.deletedConversationIDs,
            blockedKeys: storeResult.blockedKeys,
            sessionEpoch: engineCtx.sessionEpoch,
            effectsGeneration: effectsGen,
            accountIdentity: .signedIn(accountTag: accountTag),
            nextRetentionBoundaryMs: storeResult.nextRetentionBoundaryMs,
            pendingCantRemovals: pendingCantRemovals,
            localStateRowKeys: durableLocalRowKeys,
            storeReadFailed: storeReadFailed,
            nseMarksLoaded: nseFiles != nil
        )
        snapshot.leftConversationIDs = storeResult.leftConversationIDs
        snapshot.blockedAccountIDs = storeResult.blockedAccountIDs
        snapshot.hiddenMessages = storeResult.hiddenMessages
        return snapshot
    }

    public func saveLocalState(
        _ state: CountdownLocalState,
        for key: String,
        accountTag: String?,
        expectedGeneration: UInt64?
    ) async {
        guard let tag = accountTag, !tag.isEmpty, !key.isEmpty else { return }
        let writeGen: UInt64
        if let expectedGeneration {
            writeGen = expectedGeneration
        } else {
            writeGen = await effectsStore.currentGeneration(for: tag)
        }
        let currentGen = await effectsStore.currentGeneration(for: tag)
        guard currentGen == writeGen else { return }
        let sampledServerNow = clock.sampledServerNowMs()
        let effectsNowMs = sampledServerNow ?? clock.wallNowMs()
        let savedToEngine = await engine.saveCountdownLocalState(state, for: key, accountTag: tag, nowMs: sampledServerNow)
        guard savedToEngine else { return }
        #if DEBUG
        if let hook = hooks.getBeforeEffectsStoreWriteHook() {
            await hook()
        }
        #endif
        if state.rem == .consumed {
            await effectsStore.recordConsumed(key: key, accountTag: tag, nowMs: effectsNowMs, expectedGeneration: writeGen)
        }
        if let goneBoot = state.goneBoot, goneBoot == clock.bootSession {
            await effectsStore.recordGoneBoot(key: key, boot: goneBoot, accountTag: tag, nowMs: effectsNowMs, expectedGeneration: writeGen)
        }
    }

    private func resolvedIntakeJournal() async -> CountdownIntakeJournal {
        if let intakeJournal {
            if await engine.countdownIntakeJournal == nil {
                await engine.attachCountdownIntakeJournal(intakeJournal)
            }
            return intakeJournal
        }
        if let engineJournal = await engine.countdownIntakeJournal {
            return engineJournal
        }
        await engine.attachCountdownIntakeJournal(fallbackJournal)
        return fallbackJournal
    }

    public func setSignOutOpen(for accountTag: String, keepingAccountTag: String? = nil) async throws {
        let journal = await resolvedIntakeJournal()
        let retiringEpoch = await engine.countdownRetiringEpoch(for: accountTag)
        try await journal.markAllTapsLost(
            for: accountTag,
            keepingAccountTag: keepingAccountTag,
            retiringEpoch: retiringEpoch
        )
        try await effectsStore.setSignOutOpen(for: accountTag, keepingAccountTag: keepingAccountTag)
    }

    public func completeSignOut(for accountTag: String) async throws {
        try await completeSignOut(for: accountTag, keepingAccountTag: nil)
    }

    public func completeSignOut(for accountTag: String, keepingAccountTag: String?) async throws {
        let journal = await resolvedIntakeJournal()
        try await journal.dropAccountBucket(for: accountTag, keepingAccountTag: keepingAccountTag)
        try await effectsStore.completeSignOut(for: accountTag)
    }

    public func sweepOrphanJournalBuckets(
        expectedIdentity: CountdownAccountIdentityState,
        expectedSessionEpoch: Int
    ) async -> Bool {
        guard expectedIdentity != .unavailable else { return false }
        _ = await resolvedIntakeJournal()
        return await engine.sweepOrphanCountdownJournalBuckets(
            expectedIdentity: expectedIdentity,
            expectedSessionEpoch: expectedSessionEpoch
        )
    }

    public func allocateTapLc(
        for accountTag: String,
        expectedOwnership: CountdownOpOwnership?
    ) async -> Int64? {
        guard !accountTag.isEmpty else { return nil }
        let journal = await resolvedIntakeJournal()
        let floor = await engine.syncCountdownJournalFloor(for: accountTag)
        journal.raiseLcFloor(to: floor, for: accountTag)
        let fence: CountdownIntakeJournal.OwnershipFence? = expectedOwnership.flatMap { own in
            guard own.hasAccount, let tag = own.accountTag else { return nil }
            return CountdownIntakeJournal.OwnershipFence(accountTag: tag, sessionEpoch: own.sessionEpoch)
        }
        return try? await journal.allocateReadLc(accountTag: accountTag, ownership: fence)
    }

    public func appendJournalTap(
        accountTag: String,
        key: String,
        answer: CountdownJournalAnswer,
        momentServerMs: UInt64?,
        fromRow: Bool,
        postEnd: Bool,
        unread: Bool,
        unreadTarget: CountdownUnreadTarget?,
        tappedWallMs: UInt64,
        preallocatedLc: Int64?,
        plainReaction: CountdownPlainReactionPayload?,
        cantReminderRemoval: CountdownCantReminderRemoval?,
        expectedOwnership: CountdownOpOwnership?
    ) async -> CountdownJournalEntry? {
        guard !accountTag.isEmpty else { return nil }
        let journal = await resolvedIntakeJournal()
        let floor = await engine.syncCountdownJournalFloor(for: accountTag)
        journal.raiseLcFloor(to: floor, for: accountTag)
        #if DEBUG
        if let hook = hooks.getBeforeJournalAppendHook() {
            await hook(key, expectedOwnership)
        }
        #endif
        let fence: CountdownIntakeJournal.OwnershipFence? = expectedOwnership.flatMap { own in
            guard own.hasAccount, let tag = own.accountTag else { return nil }
            return CountdownIntakeJournal.OwnershipFence(accountTag: tag, sessionEpoch: own.sessionEpoch)
        }
        return try? await journal.appendTap(
            accountTag: accountTag,
            key: key,
            answer: answer,
            momentServerMs: momentServerMs,
            fromRow: fromRow,
            postEnd: postEnd,
            unread: unread,
            unreadTarget: unreadTarget,
            tappedWallMs: tappedWallMs,
            preallocatedLc: preallocatedLc,
            plainReaction: plainReaction,
            cantReminderRemoval: cantReminderRemoval,
            ownership: fence
        )
    }

    public func headJournalEntry(for accountTag: String) async -> CountdownJournalEntry? {
        guard !accountTag.isEmpty else { return nil }
        let journal = await resolvedIntakeJournal()
        return try? await journal.headEntry(for: accountTag)
    }

    @discardableResult
    public func removeJournalEntry(accountTag: String, lc: Int64) async -> Bool {
        guard !accountTag.isEmpty else { return false }
        let journal = await resolvedIntakeJournal()
        do {
            _ = try await journal.removeEntry(accountTag: accountTag, lc: lc)
            return true
        } catch {
            return false
        }
    }

    public func drainJournalEntry(
        _ entry: CountdownJournalEntry,
        accountTag: String,
        expectedOwnership: CountdownOpOwnership?,
        hasOwnDeliveredRow: Bool
    ) async -> CountdownJournalDrainOutcome {
        #if DEBUG
        if let hook = hooks.getBeforeJournalDrainHook() {
            await hook(entry)
        }
        #endif
        return await engine.drainCountdownJournalEntry(
            entry,
            accountTag: accountTag,
            expectedOwnership: expectedOwnership,
            hasOwnDeliveredRow: hasOwnDeliveredRow
        )
    }

    public func promotePendingUnread(for accountTag: String) async -> Bool {
        await engine.promotePendingUnreadCountdowns(for: accountTag)
    }

    public func processPendingLeaveCuts(for accountTag: String) async -> Bool {
        await engine.processPendingCountdownLeaveCuts(for: accountTag)
    }

    @discardableResult
    public func catchUpForTap(throughLc: Int64) async -> Bool {
        await engine.catchUpForCountdownTap(throughLc: throughLc, within: tapReadTimeoutSeconds)
    }

    public func requestCatchUp() async -> Bool {
        await engine.runCountdownCatchUp()
    }

    @discardableResult
    public func runRetentionMaintenance(sampledNowMs: UInt64?) async -> CountdownRetentionResult {
        await engine.runCountdownRetentionMaintenance(sampledNowMs: sampledNowMs)
    }

    public func isFoldHiddenSync(for key: String) -> Bool {
        hooks.isHidden(for: key)
    }

    public func isCountdownWorkLive() async -> Bool {
        await engine.countdownWorkLive
    }

    public func markCountdownWorkLive() async {
        await engine.markCountdownWorkLive()
    }

    public func hasDurableCountdownWorkOnDisk() async -> Bool {
        let openSignOut = await effectsStore.openSignOutAccountTag()
        if openSignOut != nil {
            return true
        }
        let journal = await resolvedIntakeJournal()
        return journal.hasJournalFileOnDisk
    }

    /// Builds `CountdownPhoneContext` from `snapshot`, `clock`, and notification/Live Activity
    /// settings (L2 default `unlocked = true` while running).
    public func phoneContext(
        from snapshot: CountdownFactsSnapshot,
        notifAuth: Bool = true,
        laAuth: Bool = true,
        showPreviewsAlways: Bool = true,
        unlocked: Bool = true,
        startRefused: Bool = false
    ) -> CountdownPhoneContext {
        CountdownPhoneContext(
            signedInAccountTag: snapshot.signedInAccountTag,
            signOutOpenForAccountTag: snapshot.signOutOpenForAccountTag,
            serverNowMs: clock.sampledServerNowMs(),
            wallNowMs: clock.wallNowMs(),
            bootSession: clock.bootSession,
            isForeground: snapshot.isForeground,
            unlocked: unlocked,
            notifAuth: notifAuth,
            laAuth: laAuth,
            showPreviewsAlways: showPreviewsAlways,
            startRefused: startRefused,
            readLc: snapshot.readLc,
            fullReadLc: snapshot.fullReadLc,
            nextLc: snapshot.nextLc,
            openConversationID: snapshot.openConversationID,
            sessionEpoch: snapshot.sessionEpoch
        )
    }

    // MARK: Private Store Readers (Background Queue)

    private struct StoreReadResult: Sendable {
        var foldsByKey: [String: CountdownFoldSnapshot] = [:]
        var localByKey: [String: CountdownLocalState] = [:]
        var leftKeys: Set<String> = []
        var deletedKeys: Set<String> = []
        var deletedConversationIDs: Set<String> = []
        var blockedKeys: Set<String> = []
        var leftConversationIDs: Set<String> = []
        var blockedAccountIDs: Set<String> = []
        var hiddenMessages: Set<String> = []
        var meta: CountdownAccountMeta = CountdownAccountMeta()
        var dbNextLcFloor: Int64 = CountdownChoices.initialLc
        var hasUnstampedKnown: Bool = false
        var hasExpiredKnown: Bool = false
        var nextRetentionBoundaryMs: UInt64? = nil
        /// Long countdown messages that have no short card text for their current words yet.
        var shortLabelRequests: [CountdownShortLabelRequest] = []
    }

    private nonisolated static func readStoreSnapshot(
        ownAccount: ID16,
        ownDevice: ID16?,
        accountTag: String,
        markedKeys: Set<String>,
        journalEntries: [CountdownJournalEntry],
        sampledServerNow: UInt64?,
        wallNowMs: UInt64,
        in db: Database
    ) throws -> StoreReadResult {
        let me = ownAccount.uuidString
        let blocked = try String.fetchSet(db, sql: "SELECT account_id FROM block")
        let hiddenMarks = try Set(
            Row.fetchAll(db, sql: "SELECT conversation, message FROM hidden_mark")
                .map { "\($0["conversation"] as String)/\($0["message"] as String)" }
        )
        let localByKey = try CountdownLocalStore.readAll(accountTag: accountTag, markedKeys: markedKeys, in: db)
        let meta = try CountdownActionStore.readMeta(accountTag: accountTag, in: db)
        let dbNextLcFloor = try CountdownActionStore.durableNextLcFloor(accountTag: accountTag, in: db)

        let nextRetentionBoundaryMs: UInt64?
        if let sampledServerNow {
            nextRetentionBoundaryMs = try CountdownActionStore.nextRetentionBoundaryMs(
                accountTag: accountTag,
                after: sampledServerNow,
                in: db
            )
        } else {
            nextRetentionBoundaryMs = nil
        }

        // Only compute `countdown_known` retention against sampled server time (ms); when the
        // clock is unsampled (G2), never filter or prune `countdown_known` with the wall clock.
        let knownCutoff = sampledServerNow.map { CountdownLocalStore.knownRetentionCutoff(nowMs: $0) }
        let hasUnstampedKnown: Bool
        let hasExpiredKnown: Bool
        if let knownCutoff {
            hasUnstampedKnown = try db.int("SELECT 1 FROM countdown_known WHERE created_at IS NULL LIMIT 1") != nil
            hasExpiredKnown = try db.int(
                "SELECT 1 FROM countdown_known WHERE created_at IS NOT NULL AND created_at <= ? LIMIT 1",
                [knownCutoff]
            ) != nil
        } else {
            hasUnstampedKnown = false
            hasExpiredKnown = false
        }

        // Conversation-left keys (`13.4#8left`): covers held countdowns (when removed or left on
        // another device, state == 2), unheld countdowns once the echoed leave commit lands
        // (`member.left_version IS NOT NULL`), and local `changeGroup(.leave)` immediately before
        // the echoed commit arrives (persisted in `membership_change` at `c.send_version >
        // c.membership_version` with `ownAccount` absent from `members`).
        let leftConversationRows = try Row.fetchAll(
            db,
            sql: """
                SELECT c.id, c.server_id
                FROM conversation c
                WHERE c.state = ?
                   OR (c.kind = 1 AND NOT EXISTS (
                        SELECT 1 FROM member m JOIN contact s ON s.id = m.contact_id
                        WHERE m.conversation_id = c.id AND s.account_id = ? AND m.left_version IS NULL
                      ))
                """,
            arguments: [StoredConversationState.left.rawValue, me]
        )
        var leftConversationByID: [Int64: String] = [:]
        for conv in leftConversationRows {
            leftConversationByID[conv["id"] as Int64] = conv["server_id"] as String
        }
        let pendingSendGroupRows = try Row.fetchAll(
            db,
            sql: """
                SELECT c.id, c.server_id, mc.change
                FROM conversation c
                JOIN membership_change mc
                  ON mc.conversation_id = c.id AND mc.version = c.send_version
                WHERE c.kind = 1 AND c.send_version > c.membership_version
                """
        )
        for row in pendingSendGroupRows {
            let convRow: Int64 = row["id"]
            guard leftConversationByID[convRow] == nil,
                  let change = row["change"] as Data?,
                  let (commitBytes, sig) = SignedBlob.decode(change),
                  let signed = try? SignedCommit(c: commitBytes, sig: sig),
                  !signed.commit.members.contains(where: { $0.account == ownAccount })
            else { continue }
            leftConversationByID[convRow] = row["server_id"] as String
        }
        var leftKeys = Set<String>()
        for (convRow, convServerIDString) in leftConversationByID {
            guard let convServerID = ID16(uuidString: convServerIDString) else { continue }
            let targets: [Row]
            if let knownCutoff {
                targets = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT sender_account, client_id FROM countdown WHERE conversation_id = ?
                        UNION
                        SELECT sender_account, client_id FROM countdown_known
                          WHERE conversation_id = ? AND (created_at IS NULL OR created_at > ?)
                        UNION
                        SELECT target_sender AS sender_account, target_client AS client_id FROM countdown_event WHERE conversation_id = ?
                        """,
                    arguments: [convRow, convRow, knownCutoff, convRow]
                )
            } else {
                targets = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT sender_account, client_id FROM countdown WHERE conversation_id = ?
                        UNION
                        SELECT sender_account, client_id FROM countdown_known WHERE conversation_id = ?
                        UNION
                        SELECT target_sender AS sender_account, target_client AS client_id FROM countdown_event WHERE conversation_id = ?
                        """,
                    arguments: [convRow, convRow, convRow]
                )
            }
            for t in targets {
                guard let sender = ID16(uuidString: t["sender_account"] as String),
                      let client = ID16(blob: t["client_id"] as Data)
                else { continue }
                leftKeys.insert(CountdownBody.key(conversation: convServerID, sender: sender, clientID: client))
            }
        }

        // Deleted conversations (`13.4#7`, model `Derived.answerable` `!f.deleted`):
        // `clearConversation` and `applyClear` delete `message` rows (cascading `countdown`), so
        // the fold disappears while `conversation.state = 3`, `cleared_seq > 0`, `countdown_known`,
        // and `countdown_event` remain. Expose both conversation IDs and known keys so pushed cards
        // and other artifacts end immediately without waiting for a queue drain.
        let deletedConversationRows = try Row.fetchAll(
            db,
            sql: "SELECT id, server_id FROM conversation WHERE state = ?",
            arguments: [StoredConversationState.deleted.rawValue]
        )
        var deletedConversationIDs = Set<String>()
        var deletedKeys = Set<String>()
        for conv in deletedConversationRows {
            let convRow: Int64 = conv["id"]
            let convServerIDString: String = conv["server_id"]
            deletedConversationIDs.insert(convServerIDString)
            guard let convServerID = ID16(uuidString: convServerIDString) else { continue }
            let targets: [Row]
            if let knownCutoff {
                targets = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT sender_account, client_id FROM countdown WHERE conversation_id = ?
                        UNION
                        SELECT sender_account, client_id FROM countdown_known
                          WHERE conversation_id = ? AND (created_at IS NULL OR created_at > ?)
                        UNION
                        SELECT target_sender AS sender_account, target_client AS client_id FROM countdown_event WHERE conversation_id = ?
                        """,
                    arguments: [convRow, convRow, knownCutoff, convRow]
                )
            } else {
                targets = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT sender_account, client_id FROM countdown WHERE conversation_id = ?
                        UNION
                        SELECT sender_account, client_id FROM countdown_known WHERE conversation_id = ?
                        UNION
                        SELECT target_sender AS sender_account, target_client AS client_id FROM countdown_event WHERE conversation_id = ?
                        """,
                    arguments: [convRow, convRow, convRow]
                )
            }
            for t in targets {
                guard let sender = ID16(uuidString: t["sender_account"] as String),
                      let client = ID16(blob: t["client_id"] as Data)
                else { continue }
                deletedKeys.insert(CountdownBody.key(conversation: convServerID, sender: sender, clientID: client))
            }
        }
        // Also cover countdowns erased by `applyClear` / `clearConversation` in a conversation that
        // later became active again (`cleared_seq > 0` with `countdown` gone and `countdown_known`
        // retained; exclude left conversations which belong to `leftKeys` / `13.4#8left`).
        let clearedKnownRows: [Row]
        if let knownCutoff {
            clearedKnownRows = try Row.fetchAll(
                db,
                sql: """
                    SELECT c.server_id, k.sender_account, k.client_id
                    FROM countdown_known k
                    JOIN conversation c ON c.id = k.conversation_id
                    WHERE c.cleared_seq > 0
                      AND c.state != ?
                      AND (k.created_at IS NULL OR k.created_at > ?)
                      AND NOT EXISTS (
                        SELECT 1 FROM countdown d
                        WHERE d.conversation_id = k.conversation_id
                          AND d.sender_account = k.sender_account
                          AND d.client_id = k.client_id
                      )
                    """,
                arguments: [StoredConversationState.left.rawValue, knownCutoff]
            )
        } else {
            clearedKnownRows = try Row.fetchAll(
                db,
                sql: """
                    SELECT c.server_id, k.sender_account, k.client_id
                    FROM countdown_known k
                    JOIN conversation c ON c.id = k.conversation_id
                    WHERE c.cleared_seq > 0
                      AND c.state != ?
                      AND NOT EXISTS (
                        SELECT 1 FROM countdown d
                        WHERE d.conversation_id = k.conversation_id
                          AND d.sender_account = k.sender_account
                          AND d.client_id = k.client_id
                      )
                    """,
                arguments: [StoredConversationState.left.rawValue]
            )
        }
        for row in clearedKnownRows {
            guard let convServerID = ID16(uuidString: row["server_id"] as String),
                  let sender = ID16(uuidString: row["sender_account"] as String),
                  let client = ID16(blob: row["client_id"] as Data)
            else { continue }
            deletedKeys.insert(CountdownBody.key(conversation: convServerID, sender: sender, clientID: client))
        }

        // Blocked-sender keys (`13.4#7`, model `Derived.answerable` `!blocked`): covers both held
        // countdowns and known/event-referenced keys whose fold is gone so artifacts end at once
        // without waiting for a queue drain.
        var blockedKeys = Set<String>()
        if !blocked.isEmpty {
            let blockedRows: [Row]
            if let knownCutoff {
                blockedRows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT c.server_id, d.sender_account, d.client_id
                        FROM countdown d
                        JOIN conversation c ON c.id = d.conversation_id
                        JOIN block b ON b.account_id = d.sender_account
                        UNION
                        SELECT c.server_id, k.sender_account, k.client_id
                        FROM countdown_known k
                        JOIN conversation c ON c.id = k.conversation_id
                        JOIN block b ON b.account_id = k.sender_account
                        WHERE k.created_at IS NULL OR k.created_at > ?
                        UNION
                        SELECT c.server_id, e.target_sender AS sender_account, e.target_client AS client_id
                        FROM countdown_event e
                        JOIN conversation c ON c.id = e.conversation_id
                        JOIN block b ON b.account_id = e.target_sender
                        """,
                    arguments: [knownCutoff]
                )
            } else {
                blockedRows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT c.server_id, d.sender_account, d.client_id
                        FROM countdown d
                        JOIN conversation c ON c.id = d.conversation_id
                        JOIN block b ON b.account_id = d.sender_account
                        UNION
                        SELECT c.server_id, k.sender_account, k.client_id
                        FROM countdown_known k
                        JOIN conversation c ON c.id = k.conversation_id
                        JOIN block b ON b.account_id = k.sender_account
                        UNION
                        SELECT c.server_id, e.target_sender AS sender_account, e.target_client AS client_id
                        FROM countdown_event e
                        JOIN conversation c ON c.id = e.conversation_id
                        JOIN block b ON b.account_id = e.target_sender
                        """
                )
            }
            for row in blockedRows {
                guard let convServerID = ID16(uuidString: row["server_id"] as String),
                      let sender = ID16(uuidString: row["sender_account"] as String),
                      let client = ID16(blob: row["client_id"] as Data)
                else { continue }
                blockedKeys.insert(CountdownBody.key(conversation: convServerID, sender: sender, clientID: client))
            }
        }

        // Held countdown folds across conversations that hold at least one countdown row.
        let conversations = try Row.fetchAll(
            db,
            sql: """
                SELECT DISTINCT c.id, c.server_id, c.kind, c.state, c.title, c.push_ref, c.hides_media, c.muted_until,
                  EXISTS (
                    SELECT 1 FROM member m JOIN contact s ON s.id = m.contact_id
                    WHERE m.conversation_id = c.id AND s.account_id = ? AND m.left_version IS NULL
                  ) AS is_current_member
                FROM countdown d
                JOIN conversation c ON c.id = d.conversation_id
                """,
            arguments: [me]
        )

        let recentServerCutoff: Int64? = sampledServerNow.map {
            let window = CountdownChoices.lookupHorizonMs
            return Int64(clamping: $0 > window ? $0 - window : 0)
        }
        let recentLocalCutoff: Int64 = {
            let window = CountdownChoices.lookupHorizonMs
            return Int64(clamping: wallNowMs > window ? wallNowMs - window : 0)
        }()

        var foldsByKey: [String: CountdownFoldSnapshot] = [:]
        var shortLabelRequests: [CountdownShortLabelRequest] = []
        for c in conversations {
            let convRow: Int64 = c["id"]
            let convServerIDString: String = c["server_id"]
            let isGroup = (c["kind"] as Int64) == 1
            let convState = StoredConversationState(rawValue: c["state"]) ?? .active
            let isMember = convState == .active && (!isGroup || (c["is_current_member"] as Int64) == 1)
            let isDeleted = convState == .deleted
            let isMuted = ((c["muted_until"] as Int64?) ?? 0) > Int64(clamping: wallNowMs)
            let thread: String? = c["push_ref"]
            let hidesMedia = (c["hides_media"] as Int64) == 1
            let groupTitle: String? = c["title"]
            let peerName: String?
            if !isGroup,
               let peer = try Row.fetchOne(
                   db,
                   sql: """
                       SELECT s.handle, s.display_name
                       FROM member m JOIN contact s ON s.id = m.contact_id
                       WHERE m.conversation_id = ? AND s.account_id != ? AND m.left_version IS NULL
                       LIMIT 1
                       """,
                   arguments: [convRow, me]
               ) {
                let shown = ShownName.of(name: peer["display_name"], handle: (peer["handle"] as String?) ?? "")
                peerName = shown.isEmpty ? nil : shown
            } else {
                peerName = nil
            }

            // Non-void countdowns: when clock is sampled, bound by 6-hour server-time recency
            // (fitting max 4 h + three +5 m + 15 m settle); when unsampled (G2), never use wall
            // clock to drop held server-stamped rows.
            let nonVoidIDs: [Int64]
            if let recentServerCutoff {
                nonVoidIDs = try Int64.fetchAll(
                    db,
                    sql: """
                        SELECT d.message_id
                        FROM countdown d JOIN message m ON m.id = d.message_id
                        WHERE d.conversation_id = ? AND d.void = 0
                          AND (m.server_at > ? OR (m.server_at IS NULL AND m.sent_at > ?))
                        """,
                    arguments: [convRow, recentServerCutoff, recentLocalCutoff]
                )
            } else {
                nonVoidIDs = try Int64.fetchAll(
                    db,
                    sql: """
                        SELECT d.message_id
                        FROM countdown d JOIN message m ON m.id = d.message_id
                        WHERE d.conversation_id = ? AND d.void = 0
                        """,
                    arguments: [convRow]
                )
            }

            let reads = try MessagesEngine.readCountdowns(
                nonVoidIDs,
                conversationRow: convRow,
                me: me,
                ownDevice: ownDevice,
                accountTag: accountTag,
                journalEntries: journalEntries,
                serverNowMs: sampledServerNow,
                wallNowMs: wallNowMs,
                in: db
            )
            for (messageID, read) in reads {
                var provisional = false
                var folded = read.state
                if folded == nil, read.origin == nil, !read.unsent, read.sender == ownAccount,
                   try db.int("SELECT 1 FROM message WHERE id = ? AND server_at IS NULL AND state IN (0, 1)", [messageID]) != nil {
                    let age = wallNowMs > read.sentAtMs ? wallNowMs - read.sentAtMs : 0
                    let baseNow = sampledServerNow ?? wallNowMs
                    let at = baseNow > age ? baseNow - age : 0
                    folded = CountdownTimeline.fold(.init(seq: 0, at: at, durationS: read.durationS, sender: ownAccount), events: [])
                    // A later own send on its way replaces it (owner, 2026-12-15): no card, no reminder.
                    if read.provisionalReplaced { folded?.terminal = .replaced }
                    provisional = true
                }
                guard let state = folded else { continue }
                guard let m = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT m.body, m.kind, m.card_title, a.handle, a.display_name,
                          EXISTS (SELECT 1 FROM block b WHERE b.account_id = a.account_id) AS blocked,
                          d.short_label, d.short_label_source
                        FROM message m JOIN contact a ON a.id = m.author_id LEFT JOIN countdown d ON d.message_id = m.id
                        WHERE m.id = ?
                        """,
                    arguments: [messageID]
                ) else { continue }

                let senderName = ShownName.of(name: m["display_name"], handle: (m["handle"] as String?) ?? "")
                let isMine = read.sender == ownAccount
                let title = isGroup ? (groupTitle ?? senderName) : (isMine ? (peerName ?? CountdownWords.countdown) : senderName)
                let label = MessagesEngine.countdownLabel(body: m["body"], cardTitle: m["card_title"], line: read.line)
                // The card's words when the message is too long for it (owner, 2026-12-14): the
                // model's short text made for these very words, else the words cut at a word while
                // the model is asked (only for a countdown that can still show a card).
                var shortLabel: String?
                if CountdownCardLabel.needsShortening(label) {
                    if (m["short_label_source"] as String?) == label {
                        // Asked before for these words: the model's text, or the cut if it had none.
                        shortLabel = (m["short_label"] as String?) ?? CountdownCardLabel.truncate(label)
                    } else {
                        shortLabel = CountdownCardLabel.truncate(label)
                        // Only a countdown that still runs can show a card worth the model's time.
                        if state.terminal == nil, let now = sampledServerNow, now < state.end {
                            shortLabelRequests.append(CountdownShortLabelRequest(
                                sender: read.sender.uuidString, client: read.client.uuidString, label: label
                            ))
                        }
                    }
                }
                let isHidden = hiddenMarks.contains("\(convServerIDString)/\(read.client.uuidString)")
                    || (hidesMedia && (m["kind"] as Int64) == StoredMessageKind.card.rawValue)
                let senderBlocked = (m["blocked"] as Int64) == 1
                let goingNames = state.answers.filter { $0.value == .going }.keys.compactMap { id -> String? in
                    guard !blocked.contains(id.uuidString),
                          let r = try? Row.fetchOne(db, sql: "SELECT handle, display_name FROM contact WHERE account_id = ?", arguments: [id.uuidString])
                    else { return nil }
                    return ShownName.of(name: r["display_name"], handle: (r["handle"] as String?) ?? "")
                }.sorted()
                let foldState: CountdownFoldSnapshot.State = switch state.terminal {
                case .cancelled: .cancelled
                case .replaced: .replaced
                case .unsent: .unsent
                case nil: .running
                }
                let durationMs = read.durationS * 1_000
                let startServerMs = read.origin?.at ?? (state.end > durationMs ? state.end - durationMs : 0)
                let orderFold = read.orderFold ?? CountdownOrderFold(held: true, timeline: state, actions: read.actions)
                let orderState = CountdownOrderState(
                    journal: read.journalEntries,
                    actions: read.actions,
                    cutLc: read.cutLc,
                    fold: orderFold
                )
                let isSuppressed = !CountdownOrder.lifted(
                    cutLc: read.cutLc,
                    actions: read.actions,
                    fold: orderFold
                )
                let senderLeft = isMine && (!isMember || isSuppressed)

                foldsByKey[read.key] = CountdownFoldSnapshot(
                    key: read.key,
                    conversationID: convServerIDString,
                    messageID: read.client.uuidString,
                    thread: thread,
                    title: title,
                    senderName: senderName,
                    senderAccountID: read.sender.uuidString,
                    isGroup: isGroup,
                    label: label,
                    seq: read.origin?.seq ?? 0,
                    startServerMs: startServerMs,
                    endServerMs: state.end,
                    state: foldState,
                    held: true,
                    void: false,
                    member: isMember,
                    deleted: isDeleted,
                    isMine: isMine,
                    provisional: provisional,
                    senderLeft: senderLeft,
                    goingNames: goingNames,
                    isHidden: isHidden,
                    isMuted: isMuted,
                    senderBlocked: senderBlocked,
                    historyIncomplete: false,
                    orderState: orderState
                )
                foldsByKey[read.key]?.shortLabel = shortLabel
                foldsByKey[read.key]?.replacedByKey = read.replacedByKey
            }

            // Void countdowns (stored while conversation was a request; §1.2): exposed with
            // `void = true` so `answerable == false` and stray cards end immediately.
            if let convServerID = ID16(uuidString: convServerIDString) {
                let voidRows: [Row]
                if let recentServerCutoff {
                    voidRows = try Row.fetchAll(
                        db,
                        sql: """
                            SELECT d.sender_account, d.client_id, d.duration_s, d.line, m.seq, m.server_at, m.sent_at,
                              m.state, m.body, m.kind, m.card_title, a.handle, a.display_name,
                              EXISTS (SELECT 1 FROM block b WHERE b.account_id = a.account_id) AS blocked
                            FROM countdown d JOIN message m ON m.id = d.message_id JOIN contact a ON a.id = m.author_id
                            WHERE d.conversation_id = ? AND d.void = 1
                              AND (m.server_at > ? OR (m.server_at IS NULL AND m.sent_at > ?))
                            """,
                        arguments: [convRow, recentServerCutoff, recentLocalCutoff]
                    )
                } else {
                    voidRows = try Row.fetchAll(
                        db,
                        sql: """
                            SELECT d.sender_account, d.client_id, d.duration_s, d.line, m.seq, m.server_at, m.sent_at,
                              m.state, m.body, m.kind, m.card_title, a.handle, a.display_name,
                              EXISTS (SELECT 1 FROM block b WHERE b.account_id = a.account_id) AS blocked
                            FROM countdown d JOIN message m ON m.id = d.message_id JOIN contact a ON a.id = m.author_id
                            WHERE d.conversation_id = ? AND d.void = 1
                            """,
                        arguments: [convRow]
                    )
                }
                for vr in voidRows {
                    guard let sender = ID16(uuidString: vr["sender_account"] as String),
                          let client = ID16(blob: vr["client_id"] as Data)
                    else { continue }
                    let key = CountdownBody.key(conversation: convServerID, sender: sender, clientID: client)
                    guard foldsByKey[key] == nil else { continue }
                    let durationS = UInt64(max(0, vr["duration_s"] as Int64))
                    let startMs = UInt64(max(0, (vr["server_at"] as Int64?) ?? (vr["sent_at"] as Int64)))
                    let unsent = (vr["state"] as Int64) == StoredMessageState.unsent.rawValue
                    let senderName = ShownName.of(name: vr["display_name"], handle: (vr["handle"] as String?) ?? "")
                    let isMine = sender == ownAccount
                    let title = isGroup ? (groupTitle ?? senderName) : (isMine ? (peerName ?? CountdownWords.countdown) : senderName)
                    let line = (vr["line"] as Int64?).map { Int($0) }
                    let label = MessagesEngine.countdownLabel(body: vr["body"], cardTitle: vr["card_title"], line: line)
                    let isHidden = hiddenMarks.contains("\(convServerIDString)/\(client.uuidString)")
                        || (hidesMedia && (vr["kind"] as Int64) == StoredMessageKind.card.rawValue)
                    let voidEndMs = startMs + durationS * 1_000
                    foldsByKey[key] = CountdownFoldSnapshot(
                        key: key,
                        conversationID: convServerIDString,
                        messageID: client.uuidString,
                        thread: thread,
                        title: title,
                        senderName: senderName,
                        senderAccountID: sender.uuidString,
                        isGroup: isGroup,
                        label: label,
                        seq: UInt64(max(0, (vr["seq"] as Int64?) ?? 0)),
                        startServerMs: startMs,
                        endServerMs: voidEndMs,
                        state: unsent ? .unsent : .running,
                        held: true,
                        void: true,
                        member: isMember,
                        deleted: isDeleted,
                        isMine: isMine,
                        provisional: false,
                        senderLeft: isMine && !isMember,
                        goingNames: [],
                        isHidden: isHidden,
                        isMuted: isMuted,
                        senderBlocked: (vr["blocked"] as Int64) == 1,
                        historyIncomplete: false,
                        orderState: CountdownOrderState(
                            fold: CountdownOrderFold(held: true, state: unsent ? .unsent : .running, endServerMs: voidEndMs)
                        )
                    )
                }
            }
        }

        return StoreReadResult(
            foldsByKey: foldsByKey,
            localByKey: localByKey,
            leftKeys: leftKeys,
            deletedKeys: deletedKeys,
            deletedConversationIDs: deletedConversationIDs,
            blockedKeys: blockedKeys,
            leftConversationIDs: Set(leftConversationByID.values),
            blockedAccountIDs: blocked,
            hiddenMessages: hiddenMarks,
            meta: meta,
            dbNextLcFloor: dbNextLcFloor,
            hasUnstampedKnown: hasUnstampedKnown,
            hasExpiredKnown: hasExpiredKnown,
            nextRetentionBoundaryMs: nextRetentionBoundaryMs,
            shortLabelRequests: shortLabelRequests
        )
    }
}

struct CountdownEngineContext: Sendable {
    var store: MessagesStore?
    var ownAccount: ID16?
    var ownDevice: ID16? = nil
    var signedInAccountTag: String?
    var isActive: Bool
    var nextLc: Int64 = CountdownChoices.initialLc
    var visibleConversationID: String?
    var sessionEpoch: Int = 0
    var accountIdentity: CountdownAccountIdentityState = .signedOut
    /// The photos the chat shows, by account id (lowercase UUID), the signed-in account's own
    /// included: the card's photo is the same picture (`ProfilePhotos`).
    var photos: [String: ProfilePhotoFile] = [:]
}

extension MessagesEngine {
    /// Reads session/store state and computes the per-install `accountTag` (failing closed to
    /// `nil` whenever signed out or when `.countdownTagKey` is unreadable, while preserving
    /// `.signedOut` vs `.unavailable` in `accountIdentity` for F6).
    func countdownEffectsContext(ensureTagSecret: Bool) async -> CountdownEngineContext {
        await boot()
        let identity = currentCountdownAccountIdentity(ensureSecret: ensureTagSecret)
        let tag: String? = if case .signedIn(let t) = identity { t } else { nil }
        let isSignedIn = tag != nil && store != nil && own != nil
        let nextLc: Int64
        if let tag, !tag.isEmpty {
            nextLc = await peekCountdownNextLc(for: tag)
        } else {
            nextLc = CountdownChoices.initialLc
        }
        return CountdownEngineContext(
            store: isSignedIn ? store?.base : nil,
            ownAccount: isSignedIn ? own?.account : nil,
            ownDevice: isSignedIn ? own?.device : nil,
            signedInAccountTag: tag,
            isActive: active,
            nextLc: nextLc,
            visibleConversationID: visibleConversation?.uuidString,
            sessionEpoch: currentBatchEpoch,
            accountIdentity: identity,
            photos: isSignedIn ? (photosPublished ?? [:]) : [:]
        )
    }
}
