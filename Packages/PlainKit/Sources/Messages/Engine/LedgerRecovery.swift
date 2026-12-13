import BrowserCore
import Darwin
import Foundation
import MessagesCore
import PlainSQLite
import Synchronization

/// Deterministic parse failure reading a Messages ledger or forget-note file (invalid UTF-8,
/// invalid JSON, malformed record, or an account/key identifier that is not valid hex of the
/// required byte length). Distinct from I/O read failures; carries no file contents or ids.
enum LedgerParseError: Error, Equatable, Sendable {
    case damaged
}

/// Ledger files eligible for bounded automatic recovery after
/// `FixedChoices.damagedLedgerRecoveryAttempts` consecutive boots with `LedgerParseError.damaged`.
/// `forget-local-key` is intentionally excluded (kept and skipped, never recovered).
enum RecoverableLedgerFile: String, Sendable {
    case pendingDeletes = "pending-deletes.json"
    case forgetJoinedKey = "forget-joined-key"

    var logName: StaticString {
        switch self {
        case .pendingDeletes: "pending-deletes.json"
        case .forgetJoinedKey: "forget-joined-key"
        }
    }

    var damagedFileName: String {
        "\(rawValue).damaged"
    }
}

extension MessagesEngine {
    static let ledgerDamageCountFileName = "ledger-damage-count.json"

    var ledgerDamageCountURL: URL? {
        config.directory?.appending(path: Self.ledgerDamageCountFileName)
    }

    /// Logs one content-free line for a damaged-ledger recovery step (file constant, step name,
    /// and outcome constant only — no account ids, keys, or file contents).
    nonisolated static func logLedgerRecovery(file: StaticString, step: StaticString, outcome: StaticString) {
        log.error(
            "messages.ledgerRecovery file=\(file, privacy: .public) step=\(step, privacy: .public) outcome=\(outcome, privacy: .public)"
        )
    }

    // MARK: Strict and readable-entry parsers

    /// Strictly parses `pending-deletes.json` (current `[PendingDeleteRecord]` form or legacy
    /// `[String]` form). Invalid JSON or any account id that is not valid 16-byte hex throws
    /// `LedgerParseError.damaged` for the whole ledger.
    nonisolated static func parsePendingDeletesStrict(_ data: Data) throws -> [ID16: AccountLifecycle.PendingDelete] {
        if let records = try? JSONDecoder().decode([PendingDeleteRecord].self, from: data) {
            var out: [ID16: AccountLifecycle.PendingDelete] = [:]
            for record in records {
                guard let id = Hex.decode(record.account).flatMap(ID16.init) else {
                    throw LedgerParseError.damaged
                }
                out[id] = AccountLifecycle.PendingDelete(
                    scope: record.wholeVault ? .wholeVault : .accountOnly,
                    localErased: record.localErased ?? false,
                    secretsDeleted: record.secretsDeleted ?? false
                )
            }
            return out
        }
        let legacy: [String]
        do {
            legacy = try JSONDecoder().decode([String].self, from: data)
        } catch {
            throw LedgerParseError.damaged
        }
        var out: [ID16: AccountLifecycle.PendingDelete] = [:]
        for hex in legacy {
            guard let id = Hex.decode(hex).flatMap(ID16.init) else {
                throw LedgerParseError.damaged
            }
            out[id] = AccountLifecycle.PendingDelete(scope: .wholeVault, localErased: false, secretsDeleted: false)
        }
        return out
    }

    /// Extracts only the readable entries from damaged `pending-deletes.json` bytes for recovery
    /// step 4. Returns empty if the JSON structure itself cannot be decoded.
    nonisolated static func parsePendingDeletesReadableEntries(_ data: Data) -> [ID16: AccountLifecycle.PendingDelete] {
        if let records = try? JSONDecoder().decode([PendingDeleteRecord].self, from: data) {
            var out: [ID16: AccountLifecycle.PendingDelete] = [:]
            for record in records {
                guard let id = Hex.decode(record.account).flatMap(ID16.init) else { continue }
                out[id] = AccountLifecycle.PendingDelete(
                    scope: record.wholeVault ? .wholeVault : .accountOnly,
                    localErased: record.localErased ?? false,
                    secretsDeleted: record.secretsDeleted ?? false
                )
            }
            return out
        }
        if let legacy = try? JSONDecoder().decode([String].self, from: data) {
            var out: [ID16: AccountLifecycle.PendingDelete] = [:]
            for hex in legacy {
                guard let id = Hex.decode(hex).flatMap(ID16.init) else { continue }
                out[id] = AccountLifecycle.PendingDelete(scope: .wholeVault, localErased: false, secretsDeleted: false)
            }
            return out
        }
        if let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] {
            var out: [ID16: AccountLifecycle.PendingDelete] = [:]
            for element in array {
                if let hex = element as? String {
                    guard let id = Hex.decode(hex).flatMap(ID16.init) else { continue }
                    out[id] = AccountLifecycle.PendingDelete(scope: .wholeVault, localErased: false, secretsDeleted: false)
                } else if JSONSerialization.isValidJSONObject(element),
                          let itemData = try? JSONSerialization.data(withJSONObject: element),
                          let record = try? JSONDecoder().decode(PendingDeleteRecord.self, from: itemData),
                          let id = Hex.decode(record.account).flatMap(ID16.init)
                {
                    out[id] = AccountLifecycle.PendingDelete(
                        scope: record.wholeVault ? .wholeVault : .accountOnly,
                        localErased: record.localErased ?? false,
                        secretsDeleted: record.secretsDeleted ?? false
                    )
                }
            }
            return out
        }
        return [:]
    }

    /// Strictly parses `forget-joined-key`: invalid UTF-8 or any non-empty line that fails
    /// `JoinedForgetNote.parse` throws `LedgerParseError.damaged` for the whole file.
    nonisolated static func parseJoinedForgetNotesStrict(_ data: Data) throws -> Set<String> {
        guard let text = String(data: data, encoding: .utf8) else {
            throw LedgerParseError.damaged
        }
        var out: Set<String> = []
        for sub in text.split(separator: "\n") {
            let line = String(sub)
            guard JoinedForgetNote.parse(line) != nil else {
                throw LedgerParseError.damaged
            }
            out.insert(line)
        }
        return out
    }

    /// Extracts only valid `JoinedForgetNote` lines from damaged `forget-joined-key` bytes for
    /// recovery steps 3 and 4.
    nonisolated static func parseJoinedForgetNotesReadableEntries(_ data: Data) -> [JoinedForgetNote] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { JoinedForgetNote.parse(String($0)) }
    }

    /// Strictly parses `forget-local-key`: invalid UTF-8 or any non-empty line that is not a valid
    /// 16-byte hex account id throws `LedgerParseError.damaged`.
    nonisolated static func parseWaitingForSignOutStrict(_ data: Data) throws -> [ID16] {
        guard let text = String(data: data, encoding: .utf8) else {
            throw LedgerParseError.damaged
        }
        var out: [ID16] = []
        for sub in text.split(separator: "\n") {
            guard let id = Hex.decode(String(sub)).flatMap(ID16.init) else {
                throw LedgerParseError.damaged
            }
            out.append(id)
        }
        return out
    }

    /// True when a valid parsed note in `notes` covers `(account, publicKey)`.
    nonisolated static func joinedNotesCover(
        account: ID16,
        publicKey: Bytes32,
        notes: [JoinedForgetNote]
    ) -> Bool {
        notes.contains { note in
            switch note {
            case .legacy(let noteAccount):
                noteAccount == account
            case .keyed(let noteAccount, let noteKey):
                noteAccount == account && noteKey == publicKey
            }
        }
    }

    // MARK: Persisted per-file deterministic damage count (`ledger-damage-count.json`)

    func readLedgerDamageCounts() -> [String: Int] {
        guard let url = ledgerDamageCountURL else { return [:] }
        switch FileRead.bytes(at: url) {
        case .absent, .unreadable:
            return [:]
        case .present(let data):
            guard let decoded = try? JSONDecoder().decode([String: Int].self, from: data) else {
                return [:]
            }
            var sanitized: [String: Int] = [:]
            for (key, value) in decoded where RecoverableLedgerFile(rawValue: key) != nil && value > 0 {
                sanitized[key] = value
            }
            return sanitized
        }
    }

    private func writeLedgerDamageCounts(_ counts: [String: Int]) throws {
        guard let url = ledgerDamageCountURL, let directory = config.directory else { return }
        var filtered: [String: Int] = [:]
        for (key, value) in counts where RecoverableLedgerFile(rawValue: key) != nil && value > 0 {
            filtered[key] = value
        }
        if filtered.isEmpty {
            try FileRead.removeIfPresent(at: url)
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(filtered).write(to: url, options: [.atomic])
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }

    /// Records a deterministic parse failure (`LedgerParseError.damaged`) for `file`, advancing
    /// the persisted count at most once per boot per file. In-memory engines (no directory) never
    /// count or recover.
    func recordDeterministicLedgerDamage(_ file: RecoverableLedgerFile) -> Int {
        guard config.directory != nil else { return 0 }
        let counts = readLedgerDamageCounts()
        let current = max(0, counts[file.rawValue] ?? 0)
        if ledgerDamageCountedThisBoot.contains(file.rawValue) {
            return current
        }
        var updated = counts
        let next = current + 1
        updated[file.rawValue] = next
        do {
            try writeLedgerDamageCounts(updated)
        } catch {
            Self.logFailure("messages.ledgerRecovery", error)
            return current
        }
        ledgerDamageCountedThisBoot.insert(file.rawValue)
        return next
    }

    /// Resets `file`'s persisted deterministic damage count to 0 after a successful strict read
    /// or completed recovery.
    func resetLedgerDamageCount(_ file: RecoverableLedgerFile) {
        guard config.directory != nil else { return }
        var counts = readLedgerDamageCounts()
        guard counts[file.rawValue] != nil else { return }
        counts.removeValue(forKey: file.rawValue)
        do {
            try writeLedgerDamageCounts(counts)
        } catch {
            Self.logFailure("messages.ledgerRecovery", error)
        }
    }

    /// Atomically moves a damaged file aside in the same folder, byte-identical, replacing any
    /// older `.damaged` copy (single slot).
    nonisolated static func moveDamagedLedgerAside(from sourceURL: URL, to damagedURL: URL) throws {
        if Darwin.rename(sourceURL.path, damagedURL.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    // MARK: Recovery execution (exact order: flush -> move aside -> worst case -> rewrite -> reset)

    /// Step 1 of recovery: best-effort flush of unsent `history_out` rows to the server using the
    /// engine's existing `flushHistory()` path, bounded by `config.signOutFlushWait`. A flush
    /// failure or no session never blocks recovery.
    private func flushHistoryBestEffortForLedgerRecovery(file: RecoverableLedgerFile) async {
        guard let directory = config.directory,
              let stored = current.stored,
              stored.enrolled,
              !stored.invalid,
              !stored.banned,
              let account = ID16(uuidString: stored.accountID),
              let device = stored.deviceID.flatMap(ID16.init(uuidString:))
        else {
            Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_no_session")
            return
        }
        let rawToken: Data
        switch config.secrets.readThreeWay(.session) {
        case .present(let data):
            rawToken = data
        case .absent, .unreadable:
            Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_no_token")
            return
        }
        let deviceKey: DeviceKey
        do {
            guard let loaded = try config.secrets.deviceKey() else {
                Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_no_device_key")
                return
            }
            deviceKey = loaded
        } catch {
            Self.logFailure("messages.ledgerRecovery", error)
            Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_no_device_key")
            return
        }
        let rawStore: MessagesStore
        do {
            rawStore = try MessagesStore.open(directory: directory)
        } catch {
            Self.logFailure("messages.ledgerRecovery", error)
            Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_store_unavailable")
            return
        }
        let verified: Bool
        do {
            let row = try await rawStore.read { db in
                try Row.fetchOne(db, sql: "SELECT account_id, device_key_hash FROM account WHERE id = 1")
                    .map { (accountID: $0["account_id"] as String?, keyHash: $0["device_key_hash"] as Data?) }
            }
            verified = row?.accountID == account.uuidString
                && row?.keyHash == Crypto.sha256(deviceKey.publicKey.raw).raw
        } catch {
            Self.logFailure("messages.ledgerRecovery", error)
            verified = false
        }
        guard verified else {
            rawStore.close()
            Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_store_mismatch")
            return
        }

        let flushKey = current.key
        let savedStore = current.store
        let savedToken = current.token
        let savedDeviceKey = current.deviceKey
        let savedOwn = current.own
        let savedDataKeys = current.dataKeys
        let sessionStore = SessionStore(base: rawStore)
        current.store = sessionStore
        current.token = Base64URL.encode(rawToken)
        current.deviceKey = deviceKey
        current.own = OwnIdentity(account: account, device: device, handle: stored.handle)
        current.dataKeys = nil

        let retryFlushID = UUID()
        activeSignOutRetryFlushes.insert(retryFlushID)
        defer {
            activeSignOutRetryFlushes.remove(retryFlushID)
            sessionStore.lease.revoke()
            sessionStore.close()
            if current.key == flushKey {
                current.store = savedStore
                current.token = savedToken
                current.deviceKey = savedDeviceKey
                current.own = savedOwn
                current.dataKeys = savedDataKeys
            }
        }

        let flush = MessagesEngine.$bound.withValue(flushKey) {
            MessagesEngine.$signOutRetry.withValue(true) {
                MessagesEngine.$signOutRetryFlushID.withValue(retryFlushID) {
                    Task { await self.flushHistory() }
                }
            }
        }
        let wait = config.signOutFlushWait
        var deadline: Task<Void, Never>?
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let first = RecoveryFirstToEnd(done)
            Task { await flush.value; first.end() }
            deadline = Task {
                try? await Task.sleep(for: .seconds(wait))
                first.end()
            }
        }
        deadline?.cancel()
        Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "done")
    }

    /// Recovers a deterministically damaged `pending-deletes.json` after
    /// `FixedChoices.damagedLedgerRecoveryAttempts` consecutive damaged boots.
    func recoverDamagedPendingDeletes() async {
        let file = RecoverableLedgerFile.pendingDeletes
        guard let url = pendingDeletesURL, let directory = config.directory else { return }
        let originalBytes: Data
        switch FileRead.bytes(at: url) {
        case .absent:
            resetLedgerDamageCount(file)
            cachedPendingDeletes = [:]
            pendingDeletesUnreadable = false
            return
        case .unreadable(let error):
            Self.logFailure("messages.ledgerRecovery", error)
            return
        case .present(let data):
            originalBytes = data
        }

        // Step 1: Flush unsent `history_out` rows to the server first, best effort.
        await flushHistoryBestEffortForLedgerRecovery(file: file)

        // Step 2: Move damaged file aside as `pending-deletes.json.damaged`, byte-identical.
        let damagedURL = directory.appending(path: file.damagedFileName)
        do {
            try Self.moveDamagedLedgerAside(from: url, to: damagedURL)
            Self.logLedgerRecovery(file: file.logName, step: "move_aside", outcome: "ok")
        } catch {
            Self.logFailure("messages.ledgerRecovery", error)
            Self.logLedgerRecovery(file: file.logName, step: "move_aside", outcome: "failed")
            return
        }

        if let hook = ledgerRecoveryBeforeEraseForTest {
            await hook()
        }

        // Step 3: Apply worst case for unknown entries — erase the local Messages folder using the
        // existing pending-delete local erase path (`performEraseLocal(deleteAccountKey: true)`).
        // Server and iCloud data stay untouched; Keychain account keys and `.session` are not
        // deleted in this step.
        let savedPendingFolderEraseUnreadable = pendingFolderEraseUnreadable
        let savedPendingSignOutsUnreadable = pendingSignOutsUnreadable
        let savedPendingSignOutIntentUnreadable = pendingSignOutIntentUnreadable

        if (current.stored != nil && current.stored?.invalid != true) || signOutQuarantined {
            if case .present(let raw) = config.secrets.readThreeWay(.session),
               let tokenID = AccountLifecycle.tokenID(of: raw)
            {
                do {
                    _ = try keepPendingSignOut(raw, id: tokenID, allowCurrentSession: true)
                } catch {
                    Self.logFailure("messages.pendingSignOut", error)
                }
            }
        }

        let hadLocal = current.stored != nil || localFilesState().anyPresent
        if hadLocal {
            try? savePendingFolderErase(true)
        }
        let (_, filesRemoved) = performEraseLocal(deleteAccountKey: true, notice: nil)
        let fullyErased = filesRemoved && !localFilesState().anyPresentOrUnreadable
        if fullyErased && (cachedPendingFolderErase || ((try? readPendingFolderErase()) ?? false)) {
            try? savePendingFolderErase(false)
        }
        pendingFolderEraseUnreadable = savedPendingFolderEraseUnreadable
        pendingSignOutsUnreadable = savedPendingSignOutsUnreadable
        pendingSignOutIntentUnreadable = savedPendingSignOutIntentUnreadable
        pendingDeletesUnreadable = true
        Self.logLedgerRecovery(
            file: file.logName,
            step: "apply_worst_case",
            outcome: fullyErased ? "ok" : "incomplete"
        )

        // Step 4: Write the new file from the readable entries only, or remove it if none.
        let readable = Self.parsePendingDeletesReadableEntries(originalBytes)
        do {
            try savePendingDeletes(readable)
            Self.logLedgerRecovery(
                file: file.logName,
                step: "rewrite",
                outcome: readable.isEmpty ? "removed" : "ok"
            )
        } catch {
            Self.logFailure("messages.ledgerRecovery", error)
            Self.logLedgerRecovery(file: file.logName, step: "rewrite", outcome: "failed")
            return
        }

        // Step 5: Reset count to 0, clear unreadable flag, and continue.
        resetLedgerDamageCount(file)
        cachedPendingDeletes = readable
        pendingDeletesUnreadable = false
        Self.logLedgerRecovery(file: file.logName, step: "finish", outcome: "ok")
        Self.$bound.withValue(current.key) {
            emitAccount()
        }
    }

    /// Recovers a deterministically damaged `forget-joined-key` after
    /// `FixedChoices.damagedLedgerRecoveryAttempts` consecutive damaged boots.
    func recoverDamagedForgetJoinedKey() async {
        let file = RecoverableLedgerFile.forgetJoinedKey
        guard let url = forgetJoinedKeyURL, let directory = config.directory else { return }
        let originalBytes: Data
        switch FileRead.bytes(at: url) {
        case .absent:
            resetLedgerDamageCount(file)
            return
        case .unreadable(let error):
            Self.logFailure("messages.ledgerRecovery", error)
            return
        case .present(let data):
            originalBytes = data
        }

        // Step 1: Flush unsent `history_out` rows to the server first, best effort.
        await flushHistoryBestEffortForLedgerRecovery(file: file)

        // Step 2: Move damaged file aside as `forget-joined-key.damaged`, byte-identical.
        let damagedURL = directory.appending(path: file.damagedFileName)
        do {
            try Self.moveDamagedLedgerAside(from: url, to: damagedURL)
            Self.logLedgerRecovery(file: file.logName, step: "move_aside", outcome: "ok")
        } catch {
            Self.logFailure("messages.ledgerRecovery", error)
            Self.logLedgerRecovery(file: file.logName, step: "move_aside", outcome: "failed")
            return
        }

        // Step 3: Apply worst case for unknown entries — delete every `.joined` local account key
        // not covered by a valid note in the file. Valid notes are left for normal note logic.
        let validNotes = Self.parseJoinedForgetNotesReadableEntries(originalBytes)
        var hadKeychainError = false
        do {
            let accounts = try config.secrets.localAccountKeyAccounts()
            for account in accounts {
                do {
                    guard let local = try config.secrets.localAccountKey(account),
                          local.provenance == .joined
                    else { continue }
                    if Self.joinedNotesCover(account: account, publicKey: local.key.publicKey, notes: validNotes) {
                        continue
                    }
                    try config.secrets.deleteLocalAccountKey(account)
                } catch {
                    hadKeychainError = true
                    Self.logFailure("messages.ledgerRecovery", error)
                }
            }
        } catch {
            hadKeychainError = true
            Self.logFailure("messages.ledgerRecovery", error)
        }
        Self.logLedgerRecovery(
            file: file.logName,
            step: "apply_worst_case",
            outcome: hadKeychainError ? "partial_error" : "ok"
        )

        // Step 4: Write the new file from valid notes only, or remove it if none.
        let encodedValid = Set(validNotes.map(\.encoded))
        do {
            try writeJoinedKeysToForget(encodedValid)
            Self.logLedgerRecovery(
                file: file.logName,
                step: "rewrite",
                outcome: encodedValid.isEmpty ? "removed" : "ok"
            )
        } catch {
            Self.logFailure("messages.ledgerRecovery", error)
            Self.logLedgerRecovery(file: file.logName, step: "rewrite", outcome: "failed")
            return
        }

        // Step 5: Reset count to 0 and continue; normal note logic handles remaining valid notes.
        resetLedgerDamageCount(file)
        Self.logLedgerRecovery(file: file.logName, step: "finish", outcome: "ok")
        _ = forgetNotedJoinedKeys()
    }
}

/// Resumes one waiter once, for whichever of the flush and deadline tasks finishes first.
private final class RecoveryFirstToEnd: Sendable {
    private let waiter: Mutex<CheckedContinuation<Void, Never>?>

    init(_ waiter: CheckedContinuation<Void, Never>) {
        self.waiter = Mutex(waiter)
    }

    func end() {
        let waiting = waiter.withLock { waiter -> CheckedContinuation<Void, Never>? in
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume()
    }
}
