import BrowserCore
import Darwin
import Foundation
import MessagesCore
import PlainSQLite
import Synchronization

/// A Messages ledger or forget-note file whose bytes do not parse (invalid UTF-8 or JSON, a
/// malformed record, an id that is not hex of the right length). Never an I/O failure; carries no
/// file contents or ids.
enum LedgerParseError: Error, Equatable, Sendable {
    case damaged
}

/// Ledger files recovered by themselves after `FixedChoices.damagedLedgerRecoveryAttempts`
/// consecutive boots with `LedgerParseError.damaged`. `forget-local-key` is left out on purpose:
/// kept and skipped, never recovered.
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

    /// The recovery-in-progress marker, without content: written before step 2's rename and removed
    /// only after step 5, so an interrupted recovery resumes from the `.damaged` copy.
    var recoveryMarkerFileName: String {
        "ledger-recovery-\(rawValue)"
    }
}

extension MessagesEngine {
    static let ledgerDamageCountFileName = "ledger-damage-count.json"
    static let ledgerDamageCountDamagedFileName = "ledger-damage-count.json.damaged"

    var ledgerDamageCountURL: URL? {
        config.directory?.appending(path: Self.ledgerDamageCountFileName)
    }

    var ledgerDamageCountDamagedURL: URL? {
        config.directory?.appending(path: Self.ledgerDamageCountDamagedFileName)
    }

    func ledgerRecoveryMarkerURL(for file: RecoverableLedgerFile) -> URL? {
        config.directory?.appending(path: file.recoveryMarkerFileName)
    }

    func ledgerRecoveryMarkerState(_ file: RecoverableLedgerFile) -> ThreeWayRead<FileStat> {
        guard let url = ledgerRecoveryMarkerURL(for: file) else { return .absent }
        return FileRead.stat(at: url)
    }

    private func writeLedgerRecoveryMarker(_ file: RecoverableLedgerFile) throws {
        guard let url = ledgerRecoveryMarkerURL(for: file), let directory = config.directory else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([1]).write(to: url, options: [.atomic])
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }

    private func removeLedgerRecoveryMarker(_ file: RecoverableLedgerFile) throws {
        guard let url = ledgerRecoveryMarkerURL(for: file) else { return }
        try FileRead.removeIfPresent(at: url)
        guard case .absent = FileRead.stat(at: url) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// Logs one line for a recovery step: the file constant, the step and the outcome only, never
    /// account ids, keys or file contents.
    nonisolated static func logLedgerRecovery(file: StaticString, step: StaticString, outcome: StaticString) {
        let line = "messages.ledgerRecovery file=\(file) step=\(step) outcome=\(outcome)"
        log.error(
            "messages.ledgerRecovery file=\(file, privacy: .public) step=\(step, privacy: .public) outcome=\(outcome, privacy: .public)"
        )
        ledgerRecoveryLog?(line)
    }

    // MARK: Strict and readable-entry parsers

    /// Strictly parses `pending-deletes.json` (`[PendingDeleteRecord]`, or the old `[String]`
    /// form). Invalid JSON or any account id that is not 16-byte hex throws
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

    /// The readable entries of a damaged `pending-deletes.json`, for recovery step 4. Empty if the
    /// JSON itself does not decode.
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

    /// The valid `JoinedForgetNote` lines of a damaged `forget-joined-key`, for recovery steps 3
    /// and 4. Splits the raw bytes on LF and decodes each line alone, so one line of invalid UTF-8
    /// never discards the others.
    nonisolated static func parseJoinedForgetNotesReadableEntries(_ data: Data) -> [JoinedForgetNote] {
        data.split(separator: 0x0A).compactMap { slice -> JoinedForgetNote? in
            guard let line = String(data: Data(slice), encoding: .utf8) else { return nil }
            return JoinedForgetNote.parse(line)
        }
    }

    /// Strictly parses `forget-local-key`: invalid UTF-8 or any non-empty line that is not a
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

    private enum LedgerDamageCountRead {
        case absent
        case present([String: Int])
        case damaged
        case unreadable(any Error)
    }

    /// Reads `ledger-damage-count.json`, keeping confirmed absence, bytes that do not decode and
    /// real I/O failures apart.
    private func readLedgerDamageCountsState() -> LedgerDamageCountRead {
        guard let url = ledgerDamageCountURL else { return .absent }
        switch FileRead.bytes(at: url) {
        case .absent:
            return .absent
        case .unreadable(let error):
            return .unreadable(error)
        case .present(let data):
            do {
                let decoded = try JSONDecoder().decode([String: Int].self, from: data)
                var sanitized: [String: Int] = [:]
                for (key, value) in decoded where RecoverableLedgerFile(rawValue: key) != nil && value > 0 {
                    sanitized[key] = value
                }
                return .present(sanitized)
            } catch {
                return .damaged
            }
        }
    }

    /// Three-way read of `ledger-damage-count.json`; bytes that do not decode are
    /// `LedgerParseError.damaged`.
    func readLedgerDamageCountsThreeWay() -> ThreeWayRead<[String: Int]> {
        switch readLedgerDamageCountsState() {
        case .absent:
            return .absent
        case .present(let counts):
            return .present(counts)
        case .damaged:
            return .unreadable(LedgerParseError.damaged)
        case .unreadable(let error):
            return .unreadable(error)
        }
    }

    func readLedgerDamageCounts() -> [String: Int] {
        switch readLedgerDamageCountsState() {
        case .present(let counts):
            return counts
        case .absent, .damaged, .unreadable:
            return [:]
        }
    }

    /// Loads `ledger-damage-count.json` for read-modify-write. A corrupt file is moved aside as
    /// `ledger-damage-count.json.damaged` (one slot, never deleted) and the counts restart at 0. A
    /// real I/O failure sets `ledgerDamageCountUnreadableThisBoot` and returns nil.
    private func loadLedgerDamageCountsForUpdate() -> [String: Int]? {
        switch readLedgerDamageCountsState() {
        case .absent:
            return [:]
        case .present(let existing):
            return existing
        case .damaged:
            guard let url = ledgerDamageCountURL, let damagedURL = ledgerDamageCountDamagedURL else {
                return [:]
            }
            do {
                try Self.moveDamagedLedgerAside(from: url, to: damagedURL)
            } catch {
                ledgerDamageCountUnreadableThisBoot = true
                Self.logFailure("messages.ledgerRecovery", error)
                return nil
            }
            Self.logLedgerRecovery(file: "ledger-damage-count.json", step: "move_aside", outcome: "reset")
            return [:]
        case .unreadable(let error):
            ledgerDamageCountUnreadableThisBoot = true
            Self.logFailure("messages.ledgerRecovery", error)
            return nil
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

    /// Counts one parse failure (`LedgerParseError.damaged`) for `file`, at most once per boot per
    /// file. In-memory engines (no directory) never count or recover. A real I/O failure reading
    /// the count file forbids any change to it for the rest of this boot, so another file's count
    /// is never overwritten.
    func recordDeterministicLedgerDamage(_ file: RecoverableLedgerFile) -> Int {
        guard config.directory != nil else { return 0 }
        guard !ledgerDamageCountUnreadableThisBoot else { return 0 }
        guard let counts = loadLedgerDamageCountsForUpdate() else { return 0 }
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

    /// Sets `file`'s damage count to 0 after a successful strict read or a completed recovery.
    /// Never rewrites the count file on a real I/O failure.
    func resetLedgerDamageCount(_ file: RecoverableLedgerFile) {
        _ = resetLedgerDamageCountChecked(file)
    }

    private func resetLedgerDamageCountChecked(_ file: RecoverableLedgerFile) -> Bool {
        guard config.directory != nil else { return true }
        guard !ledgerDamageCountUnreadableThisBoot else { return false }
        guard var counts = loadLedgerDamageCountsForUpdate() else { return false }
        guard counts[file.rawValue] != nil else { return true }
        counts.removeValue(forKey: file.rawValue)
        do {
            try writeLedgerDamageCounts(counts)
            return true
        } catch {
            Self.logFailure("messages.ledgerRecovery", error)
            return false
        }
    }

    /// Atomically moves a damaged file aside in the same folder, byte-identical, replacing any
    /// older `.damaged` copy (one slot).
    nonisolated static func moveDamagedLedgerAside(from sourceURL: URL, to damagedURL: URL) throws {
        if Darwin.rename(sourceURL.path, damagedURL.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    // MARK: Recovery execution (exact order: flush/capture -> move aside -> save leftovers & worst case -> rewrite -> reset)

    /// What step 1's best-effort history flush and leftovers capture came to, before a store erase.
    enum RecoveryCapture: Sendable {
        case nothing
        case captured(SignOutLeftovers?)
        case storeMismatch
        case unprovenToken
        case failed
    }

    /// Step 1 of recovery: flushes unsent `history_out` rows to the server, best effort and at most
    /// `config.signOutFlushWait`, then captures the remaining unsent account data into sealed
    /// leftovers before the store closes.
    private func flushHistoryBestEffortForLedgerRecovery(
        file: RecoverableLedgerFile,
        captureLeftovers: Bool = true
    ) async -> RecoveryCapture {
        guard let directory = config.directory,
              let stored = current.stored,
              !stored.invalid,
              !stored.banned,
              let account = ID16(uuidString: stored.accountID)
        else {
            Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_no_session")
            return .nothing
        }
        if !stored.enrolled, !captureLeftovers {
            Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_not_enrolled")
            return .nothing
        }
        let rawToken: Data
        switch config.secrets.readThreeWay(.session) {
        case .present(let data):
            rawToken = data
        case .absent:
            Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_no_token")
            return .nothing
        case .unreadable(let error):
            Self.logFailure("messages.ledgerRecovery", error)
            Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_no_token")
            return .failed
        }
        guard let tokenID = AccountLifecycle.tokenID(of: rawToken),
              let expectedTokenID = stored.tokenID.flatMap(Hex.decode).flatMap(ID16.init),
              tokenID == expectedTokenID
        else {
            return .unprovenToken
        }
        let deviceKey: DeviceKey
        do {
            guard let loaded = try config.secrets.deviceKey() else {
                Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_no_device_key")
                return .nothing
            }
            deviceKey = loaded
        } catch {
            Self.logFailure("messages.ledgerRecovery", error)
            Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_no_device_key")
            return .failed
        }
        switch FileRead.stat(at: directory.appending(path: "messages.sqlite")) {
        case .absent:
            Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_store_unavailable")
            return .nothing
        case .unreadable(let error):
            Self.logFailure("messages.ledgerRecovery", error)
            Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_store_unavailable")
            return .failed
        case .present:
            break
        }
        let rawStore: MessagesStore
        do {
            rawStore = try MessagesStore.open(directory: directory)
        } catch {
            Self.logFailure("messages.ledgerRecovery", error)
            Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_store_unavailable")
            return .failed
        }
        let verifiedDevice: ID16?
        do {
            let row = try await rawStore.read { db in
                try Row.fetchOne(db, sql: "SELECT account_id, device_id, device_key_hash FROM account WHERE id = 1")
                    .map { (accountID: $0["account_id"] as String?, deviceID: $0["device_id"] as String?, keyHash: $0["device_key_hash"] as Data?) }
            }
            let verified = row?.accountID == account.uuidString
                && row?.keyHash == Crypto.sha256(deviceKey.publicKey.raw).raw
            verifiedDevice = verified
                ? (stored.deviceID.flatMap(ID16.init(uuidString:)) ?? row?.deviceID.flatMap(ID16.init(uuidString:)))
                : nil
        } catch {
            rawStore.close()
            Self.logFailure("messages.ledgerRecovery", error)
            Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_store_unavailable")
            return .failed
        }
        guard let device = verifiedDevice else {
            rawStore.close()
            Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_store_mismatch")
            return .storeMismatch
        }

        // The decisions under way finish on the store they began with.
        await settleTrustTurns()
        let flushKey = current.key
        let savedStore = current.store
        let savedToken = current.token
        let savedDeviceKey = current.deviceKey
        let savedOwn = current.own
        let savedDataKeys = current.dataKeys
        let savedAccountKey = current.cachedAccountKey
        let savedPrekeyCache = current.prekeyCache
        let savedTrust = current.trust.interrupted()
        let savedSeen = current.seenSettings
        let savedLastSettings = current.lastSettings
        let savedProfilePhoto = current.profilePhoto
        let savedProfilePhotoLoaded = current.profilePhotoLoaded
        let sessionStore = SessionStore(base: rawStore)
        current.store = sessionStore
        current.token = Base64URL.encode(rawToken)
        current.deviceKey = deviceKey
        current.own = OwnIdentity(account: account, device: device, handle: stored.handle)
        current.dataKeys = nil
        current.cachedAccountKey = nil
        current.prekeyCache = [:]
        // What this account's session still owes its store; never another account's.
        let isSameAccount = session.flatMap { ID16(uuidString: $0.accountID) } == account
        current.trust = isSameAccount ? savedTrust.owed() : TrustCache()
        if !isSameAccount { current.seenSettings = nil }
        current.lastSettings = nil
        current.profilePhoto = nil
        current.profilePhotoLoaded = false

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
                current.cachedAccountKey = savedAccountKey
                current.prekeyCache = savedPrekeyCache
                // What this settled is not owed again; the pins are read from the store.
                current.trust = isSameAccount ? current.trust.owed() : savedTrust
                current.seenSettings = savedSeen
                current.lastSettings = savedLastSettings
                current.profilePhoto = savedProfilePhoto
                current.profilePhotoLoaded = savedProfilePhotoLoaded
            }
        }

        if stored.enrolled {
            _ = await MessagesEngine.$bound.withValue(flushKey) {
                await self.pin(of: account)
            }

            let flush = MessagesEngine.$bound.withValue(flushKey) {
                MessagesEngine.$signOutRetry.withValue(true) {
                    MessagesEngine.$signOutRetryFlushID.withValue(retryFlushID) {
                        Task { await self.flushHistory(evenIfStopped: true, flushSessionLeftovers: false) }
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
        } else {
            Self.logLedgerRecovery(file: file.logName, step: "flush_history", outcome: "skipped_not_enrolled")
        }

        guard captureLeftovers else {
            return .nothing
        }
        guard current.key == flushKey, current.live else {
            return .nothing
        }
        do {
            let leftovers = try await MessagesEngine.$bound.withValue(flushKey) {
                if self.current.trust[account] == nil {
                    _ = await self.pin(of: account)
                }
                return try await self.accountDataLeftovers(strict: true)
            }
            return .captured(leftovers)
        } catch {
            Self.logFailure("messages.ledgerRecovery", error)
            return .failed
        }
    }

    /// Erases local Messages data (`messages.sqlite`, `-wal`, `-shm`, `Attachments`,
    /// `profile-photo.jpg`, `scratch`, `Transfers`, shared trust caches) but keeps `session.json`,
    /// Keychain `.session`, the account keys, the sealed leftovers (`signout-*.json`,
    /// `later-*.json`) and any remembered Sign Out intent. Callers first save unsent account data
    /// into leftovers, except when the store cannot be attributed to this phone's session and
    /// device key. Sets `stored.enrolled` to false (keeping `deviceID`, `tokenID` and join
    /// checkpoints), so Messages reloads from the server like a fresh install already signed in.
    /// True only when every removal, absence check and session save succeeds.
    private func eraseLocalMessagesDataKeepingSession() -> Bool {
        let key = current.key
        let oldStore = current.store
        let provisional = current.provisionalStores
        current.provisionalStores = []
        current.store = nil
        oldStore?.lease.revoke()
        oldStore?.close()
        for opened in provisional { opened.close() }

        let storeRemoved = removeStoreFiles(expected: key)
        let photoRemoved = removeProfilePhotoFile(expected: key)
        var extraRemoved = true
        if let directory = config.directory {
            for name in ["scratch", "Transfers"] {
                let target = directory.appending(path: name)
                do {
                    try FileRead.removeIfPresent(at: target)
                } catch {
                    Self.logFailure("messages.ledgerRecovery", error)
                    extraRemoved = false
                }
                if case .absent = FileRead.stat(at: target) {
                    // Confirmed absent.
                } else {
                    extraRemoved = false
                }
            }
        }
        var sharedRemoved = true
        if let files = config.shared {
            sharedRemoved = Self.$bound.withValue(key) {
                removeSharedTrustSnapshot(in: files)
            }
        }

        // Verify all data files are confirmed absent (neither present nor unreadable).
        var dataAbsent = true
        if let directory = config.directory {
            for name in Self.storeFileNames {
                if case .absent = FileRead.stat(at: directory.appending(path: name)) {
                    // Confirmed absent.
                } else {
                    dataAbsent = false
                }
            }
        }
        if let photoURL = ownPhotoURL {
            if case .absent = FileRead.stat(at: photoURL) {
                // Confirmed absent.
            } else {
                dataAbsent = false
            }
        }
        guard storeRemoved, photoRemoved, extraRemoved, sharedRemoved, dataAbsent else {
            return false
        }

        // Clear in-memory cached state derived from the erased local store and photo.
        current.own = nil
        current.deviceKey = nil
        current.trust = TrustCache()
        current.seenSettings = nil
        current.chains = [:]
        current.offered = [:]
        current.dataKeys = nil
        current.cachedAccountKey = nil
        current.prekeyCache = [:]
        current.lastSettings = nil
        current.profilePhoto = nil
        current.profilePhotoLoaded = false
        current.photosPublished = nil
        current.photoCheckAt = nil
        current.transfersRecovered = false
        current.stagingFolder = nil
        current.commentsDeletingKnown = nil

        // An active session needs fresh enrollment, so Messages makes the store again and reloads
        // history, settings and profile from the server while staying signed in.
        if let previousStored = current.stored, !previousStored.invalid {
            var updated = previousStored
            updated.enrolled = false
            updated.enrollmentKey = nil
            updated.enrollmentPrekeys = nil
            updated.profileRevision = nil
            updated.profilePending = nil
            updated.profileAsk = nil
            updated.blocksSyncOwed = nil
            if updated != previousStored {
                current.stored = updated
                let saved = Self.$bound.withValue(key) { saveSession() }
                if !saved {
                    current.stored = previousStored
                    return false
                }
            }
        }
        return true
    }

    /// Recovers a damaged `pending-deletes.json` after `FixedChoices.damagedLedgerRecoveryAttempts`
    /// consecutive damaged boots, or resumes an interrupted recovery from
    /// `pending-deletes.json.damaged`.
    func recoverDamagedPendingDeletes() async {
        let file = RecoverableLedgerFile.pendingDeletes
        guard let url = pendingDeletesURL, let directory = config.directory else { return }
        let damagedURL = directory.appending(path: file.damagedFileName)

        let markerAlreadyPresent: Bool
        switch ledgerRecoveryMarkerState(file) {
        case .present:
            markerAlreadyPresent = true
        case .absent:
            markerAlreadyPresent = false
        case .unreadable(let error):
            Self.logFailure("messages.ledgerRecovery", error)
            return
        }

        let originalBytes: Data
        var needsMoveAside = false

        if markerAlreadyPresent {
            switch FileRead.bytes(at: url) {
            case .present(let data):
                if (try? Self.parsePendingDeletesStrict(data)) == nil {
                    originalBytes = data
                    needsMoveAside = true
                } else {
                    switch FileRead.bytes(at: damagedURL) {
                    case .present(let damagedData):
                        originalBytes = damagedData
                    case .absent:
                        originalBytes = data
                    case .unreadable(let error):
                        Self.logFailure("messages.ledgerRecovery", error)
                        return
                    }
                }
            case .absent:
                switch FileRead.bytes(at: damagedURL) {
                case .present(let damagedData):
                    originalBytes = damagedData
                case .absent:
                    originalBytes = Data()
                case .unreadable(let error):
                    Self.logFailure("messages.ledgerRecovery", error)
                    return
                }
            case .unreadable(let error):
                Self.logFailure("messages.ledgerRecovery", error)
                return
            }
        } else {
            switch FileRead.bytes(at: url) {
            case .absent:
                _ = resetLedgerDamageCountChecked(file)
                cachedPendingDeletes = [:]
                pendingDeletesUnreadable = false
                return
            case .unreadable(let error):
                Self.logFailure("messages.ledgerRecovery", error)
                return
            case .present(let data):
                originalBytes = data
                needsMoveAside = true
            }
        }

        let capture: RecoveryCapture
        if needsMoveAside {
            // Step 1: flush unsent history rows to the server, best effort, and capture the
            // remaining unsent account data into sealed leftovers.
            capture = await flushHistoryBestEffortForLedgerRecovery(file: file)

            // The marker goes down BEFORE step 2's rename, so a crash after the rename resumes from
            // `.damaged` instead of taking absence for empty.
            do {
                try writeLedgerRecoveryMarker(file)
            } catch {
                Self.logFailure("messages.ledgerRecovery", error)
                Self.logLedgerRecovery(file: file.logName, step: "mark_in_progress", outcome: "failed")
                return
            }

            // Step 2: Move damaged file aside as `pending-deletes.json.damaged`, byte-identical.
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

            #if DEBUG
            if let abortHook = ledgerRecoveryAbortAfterMoveForTest {
                let shouldAbort = await abortHook()
                if shouldAbort { return }
            }
            #endif
        } else {
            Self.logLedgerRecovery(file: file.logName, step: "resume", outcome: "from_damaged")
            capture = await flushHistoryBestEffortForLedgerRecovery(file: file)
            if let hook = ledgerRecoveryBeforeEraseForTest {
                await hook()
            }
        }

        // Step 3: assume the worst of unknown entries. Durably save any captured unsent account
        // data into sealed leftovers under the owning token id (the remembered Sign Out's, BEFORE
        // writing `.signOutToken`, or the live session's), then erase local Messages data but keep
        // `session.json` and Keychain `.session`. Never queue a live session's token as a pending
        // sign-out. If the capture or the save fails, defer and keep the marker for the next boot.
        // A store whose account row does not match this phone's session and device key is erased
        // without capture (no token this phone holds may send those rows).
        if sessionFileUnreadable || pendingSignOutIntentUnreadable {
            Self.logLedgerRecovery(file: file.logName, step: "apply_worst_case", outcome: "deferred_unreadable_state")
            return
        }
        if !pendingSignOutIntentClearOwed, cachedPendingSignOutIntent != nil,
           case .unreadable = currentSignOutIntentOwnerThreeWay()
        {
            Self.logLedgerRecovery(file: file.logName, step: "apply_worst_case", outcome: "deferred_signout_token")
            return
        }
        let capturedLeftovers: SignOutLeftovers?
        let hasCaptured: Bool
        switch capture {
        case .nothing:
            capturedLeftovers = nil
            hasCaptured = false
        case .captured(let left):
            capturedLeftovers = left
            hasCaptured = true
        case .storeMismatch:
            // Those rows belong to no token this phone holds (docs/decisions.md, "Damaged-ledger
            // recovery erases a store it cannot attribute").
            Self.logLedgerRecovery(file: file.logName, step: "capture_leftovers", outcome: "skipped_store_mismatch")
            capturedLeftovers = nil
            hasCaptured = false
        case .unprovenToken:
            // Keychain `.session` cannot be proven to be `session.json`'s token: skip the capture,
            // leave any leftovers file as it is, and go on to the erase.
            Self.logLedgerRecovery(file: file.logName, step: "capture_leftovers", outcome: "skipped_unproven_token")
            capturedLeftovers = nil
            hasCaptured = false
        case .failed:
            Self.logLedgerRecovery(file: file.logName, step: "capture_leftovers", outcome: "deferred_capture_failed")
            return
        }
        if signOutQuarantined {
            guard let intent = cachedPendingSignOutIntent,
                  let intentTokenID = Hex.decode(intent.tokenID).flatMap(ID16.init),
                  let intentAccount = ID16(uuidString: intent.accountID)
            else {
                Self.logLedgerRecovery(file: file.logName, step: "apply_worst_case", outcome: "deferred_signout_token")
                return
            }
            switch config.secrets.readThreeWay(.session) {
            case .present(let raw):
                guard let tokenID = AccountLifecycle.tokenID(of: raw), tokenID == intentTokenID else {
                    Self.logLedgerRecovery(file: file.logName, step: "apply_worst_case", outcome: "deferred_signout_token")
                    return
                }
                if hasCaptured {
                    do {
                        try saveLeftovers(merging: capturedLeftovers, id: intentTokenID, expectedAccount: intent.accountID)
                    } catch {
                        Self.logFailure("messages.ledgerRecovery", error)
                        Self.logLedgerRecovery(file: file.logName, step: "capture_leftovers", outcome: "deferred_capture_save_failed")
                        return
                    }
                }
                do {
                    try vault.record(raw, .unknown(intentAccount), nowMs: nowMs)
                } catch {
                    Self.logFailure("messages.resetProof", error)
                    Self.logLedgerRecovery(file: file.logName, step: "apply_worst_case", outcome: "deferred_signout_token")
                    return
                }
                do {
                    try config.secrets.write(.signOutToken(tokenID), raw)
                } catch {
                    Self.logFailure("messages.pendingSignOut", error)
                    Self.logLedgerRecovery(file: file.logName, step: "apply_worst_case", outcome: "deferred_signout_token")
                    return
                }
            case .absent:
                guard case .present(let raw) = config.secrets.readThreeWay(.signOutToken(intentTokenID)) else {
                    Self.logLedgerRecovery(file: file.logName, step: "apply_worst_case", outcome: "deferred_signout_token")
                    return
                }
                if hasCaptured {
                    do {
                        try saveLeftovers(merging: capturedLeftovers, id: intentTokenID, expectedAccount: intent.accountID)
                    } catch {
                        Self.logFailure("messages.ledgerRecovery", error)
                        Self.logLedgerRecovery(file: file.logName, step: "capture_leftovers", outcome: "deferred_capture_save_failed")
                        return
                    }
                }
                do {
                    try vault.record(raw, .unknown(intentAccount), nowMs: nowMs)
                } catch {
                    Self.logFailure("messages.resetProof", error)
                    Self.logLedgerRecovery(file: file.logName, step: "apply_worst_case", outcome: "deferred_signout_token")
                    return
                }
            case .unreadable:
                Self.logLedgerRecovery(file: file.logName, step: "apply_worst_case", outcome: "deferred_signout_token")
                return
            }
        } else if hasCaptured {
            guard let storedAccount = current.stored?.accountID else {
                Self.logLedgerRecovery(file: file.logName, step: "capture_leftovers", outcome: "deferred_capture_save_failed")
                return
            }
            let liveTokenID: ID16?
            switch config.secrets.readThreeWay(.session) {
            case .present(let raw):
                if let tokenID = AccountLifecycle.tokenID(of: raw),
                   let expectedTokenID = current.stored?.tokenID.flatMap(Hex.decode).flatMap(ID16.init),
                   tokenID == expectedTokenID
                {
                    liveTokenID = tokenID
                } else if capturedLeftovers == nil {
                    Self.logLedgerRecovery(file: file.logName, step: "capture_leftovers", outcome: "skipped_unproven_token")
                    liveTokenID = nil
                } else {
                    Self.logLedgerRecovery(file: file.logName, step: "capture_leftovers", outcome: "deferred_capture_save_failed")
                    return
                }
            case .absent, .unreadable:
                Self.logLedgerRecovery(file: file.logName, step: "capture_leftovers", outcome: "deferred_capture_save_failed")
                return
            }
            if let liveTokenID {
                var liveLeftovers = capturedLeftovers
                if liveLeftovers != nil {
                    liveLeftovers?.liveOwned = true
                }
                do {
                    try saveLeftovers(merging: liveLeftovers, id: liveTokenID, expectedAccount: storedAccount)
                } catch {
                    Self.logFailure("messages.ledgerRecovery", error)
                    Self.logLedgerRecovery(file: file.logName, step: "capture_leftovers", outcome: "deferred_capture_save_failed")
                    return
                }
            }
        }

        guard eraseLocalMessagesDataKeepingSession() else {
            Self.logLedgerRecovery(file: file.logName, step: "apply_worst_case", outcome: "failed")
            return
        }
        Self.logLedgerRecovery(file: file.logName, step: "apply_worst_case", outcome: "ok")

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

        // Step 5: reset the count, remove the marker, clear the unreadable flag.
        guard resetLedgerDamageCountChecked(file) else {
            Self.logLedgerRecovery(file: file.logName, step: "finish", outcome: "count_reset_failed")
            return
        }
        do {
            try removeLedgerRecoveryMarker(file)
        } catch {
            Self.logFailure("messages.ledgerRecovery", error)
            Self.logLedgerRecovery(file: file.logName, step: "finish", outcome: "marker_remove_failed")
            return
        }
        cachedPendingDeletes = readable
        pendingDeletesUnreadable = false
        if current.stored == nil, !pendingFolderEraseUnreadable {
            cachedPendingFolderErase = (try? readPendingFolderErase()) ?? cachedPendingFolderErase
        }
        Self.logLedgerRecovery(file: file.logName, step: "finish", outcome: "ok")
        Self.$bound.withValue(current.key) {
            emitAccount()
        }
    }

    /// Recovers a damaged `forget-joined-key` after `FixedChoices.damagedLedgerRecoveryAttempts`
    /// consecutive damaged boots, or resumes an interrupted recovery from
    /// `forget-joined-key.damaged`.
    func recoverDamagedForgetJoinedKey() async {
        let file = RecoverableLedgerFile.forgetJoinedKey
        guard let url = forgetJoinedKeyURL, let directory = config.directory else { return }
        let damagedURL = directory.appending(path: file.damagedFileName)

        let markerAlreadyPresent: Bool
        switch ledgerRecoveryMarkerState(file) {
        case .present:
            markerAlreadyPresent = true
        case .absent:
            markerAlreadyPresent = false
        case .unreadable(let error):
            Self.logFailure("messages.ledgerRecovery", error)
            return
        }

        let originalBytes: Data
        var needsMoveAside = false

        if markerAlreadyPresent {
            switch FileRead.bytes(at: url) {
            case .present(let data):
                if (try? Self.parseJoinedForgetNotesStrict(data)) == nil {
                    originalBytes = data
                    needsMoveAside = true
                } else {
                    switch FileRead.bytes(at: damagedURL) {
                    case .present(let damagedData):
                        originalBytes = damagedData
                    case .absent:
                        originalBytes = data
                    case .unreadable(let error):
                        Self.logFailure("messages.ledgerRecovery", error)
                        return
                    }
                }
            case .absent:
                switch FileRead.bytes(at: damagedURL) {
                case .present(let damagedData):
                    originalBytes = damagedData
                case .absent:
                    originalBytes = Data()
                case .unreadable(let error):
                    Self.logFailure("messages.ledgerRecovery", error)
                    return
                }
            case .unreadable(let error):
                Self.logFailure("messages.ledgerRecovery", error)
                return
            }
        } else {
            switch FileRead.bytes(at: url) {
            case .absent:
                _ = resetLedgerDamageCountChecked(file)
                return
            case .unreadable(let error):
                Self.logFailure("messages.ledgerRecovery", error)
                return
            case .present(let data):
                originalBytes = data
                needsMoveAside = true
            }
        }

        if needsMoveAside {
            // Step 1: Flush unsent `history_out` rows to the server first, best effort.
            _ = await flushHistoryBestEffortForLedgerRecovery(file: file, captureLeftovers: false)

            // The marker goes down BEFORE step 2's rename, so a crash after the rename resumes from
            // `.damaged` instead of taking absence for empty.
            do {
                try writeLedgerRecoveryMarker(file)
            } catch {
                Self.logFailure("messages.ledgerRecovery", error)
                Self.logLedgerRecovery(file: file.logName, step: "mark_in_progress", outcome: "failed")
                return
            }

            // Step 2: Move damaged file aside as `forget-joined-key.damaged`, byte-identical.
            do {
                try Self.moveDamagedLedgerAside(from: url, to: damagedURL)
                Self.logLedgerRecovery(file: file.logName, step: "move_aside", outcome: "ok")
            } catch {
                Self.logFailure("messages.ledgerRecovery", error)
                Self.logLedgerRecovery(file: file.logName, step: "move_aside", outcome: "failed")
                return
            }

            #if DEBUG
            if let abortHook = ledgerRecoveryAbortAfterMoveForTest {
                let shouldAbort = await abortHook()
                if shouldAbort { return }
            }
            #endif
        } else {
            Self.logLedgerRecovery(file: file.logName, step: "resume", outcome: "from_damaged")
        }

        // Step 3: assume the worst of unknown entries. Delete every `.joined` local account key
        // that no valid note covers, except the signed-in account's. Valid notes are left for the
        // normal note logic.
        //
        // Never the signed-in account's `.joined` key: a forget note is written before its
        // account's session token goes, and sign-in is refused while the note stands, so a damaged
        // note cannot belong to the live account.
        if sessionFileUnreadable {
            Self.logLedgerRecovery(file: file.logName, step: "apply_worst_case", outcome: "deferred_unreadable_session")
            return
        }
        let signedInAccount: ID16?
        if let stored = current.stored, !stored.invalid, let account = ID16(uuidString: stored.accountID) {
            switch config.secrets.readThreeWay(.session) {
            case .present(let raw):
                if let expectedHex = stored.tokenID {
                    signedInAccount = AccountLifecycle.tokenID(of: raw)?.hex == expectedHex ? account : nil
                } else {
                    signedInAccount = account
                }
            case .absent:
                signedInAccount = nil
            case .unreadable(let error):
                Self.logFailure("messages.ledgerRecovery", error)
                Self.logLedgerRecovery(file: file.logName, step: "apply_worst_case", outcome: "deferred_unreadable_session")
                return
            }
        } else {
            signedInAccount = nil
        }

        let validNotes = Self.parseJoinedForgetNotesReadableEntries(originalBytes)
        var hadKeychainError = false
        do {
            let accounts = try config.secrets.localAccountKeyAccounts()
            for account in accounts {
                if account == signedInAccount {
                    continue
                }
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
        guard !hadKeychainError else {
            Self.logLedgerRecovery(file: file.logName, step: "apply_worst_case", outcome: "failed")
            return
        }
        Self.logLedgerRecovery(file: file.logName, step: "apply_worst_case", outcome: "ok")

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

        // Step 5: reset the count and remove the marker; the normal note logic handles the valid
        // notes left.
        guard resetLedgerDamageCountChecked(file) else {
            Self.logLedgerRecovery(file: file.logName, step: "finish", outcome: "count_reset_failed")
            return
        }
        do {
            try removeLedgerRecoveryMarker(file)
        } catch {
            Self.logFailure("messages.ledgerRecovery", error)
            Self.logLedgerRecovery(file: file.logName, step: "finish", outcome: "marker_remove_failed")
            return
        }
        Self.logLedgerRecovery(file: file.logName, step: "finish", outcome: "ok")
        _ = forgetNotedJoinedKeys()
    }
}

/// Resumes a waiter once, for whichever of the flush and deadline tasks finishes first.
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
