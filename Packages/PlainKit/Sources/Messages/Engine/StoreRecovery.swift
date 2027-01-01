import Foundation
import MessagesCore
import PlainSQLite
import SQLite3

/// What becomes of a `messages.sqlite` that is damaged (storage S11.4). `step` is the one place that
/// decides to delete it, from evidence alone.
enum StoreRecovery {
    /// `store-reset`: written before the reset deletes anything, removed when all of it is done.
    enum Marker: CaseIterable, Sendable { case absent, present, unreadable }

    enum Look: CaseIterable, Sendable {
        case opened
        /// SQLite read the file and says it is damaged, or no database.
        case damaged
        /// A database with no account row, under a session that enrolled one.
        case empty
        /// Any other failure: nothing is known about the file.
        case failed
    }

    /// How far the damage met inside an open store has come (`store-check`).
    enum Stage: String, Codable, CaseIterable, Sendable {
        /// A step failed on it: the next launch repairs.
        case failed
        /// A repair was tried and the fault stayed.
        case repaired
        /// The same kind of step failed on it again after the repair.
        case failedAgain
    }

    struct Evidence: Equatable, Sendable {
        var marker: Marker
        /// Nil before the first look, and after a repair until the next one.
        var look: Look?
        /// This launch's repair.
        var repair: RepairResult?
        var stage: Stage?
        /// One reset a launch: a store that is damaged again at once waits for the next.
        var wasReset = false
    }

    enum Step: Equatable, Sendable { case look, repair, use, wait, reset }

    static func step(_ e: Evidence) -> Step {
        switch e.marker {
        case .unreadable: return .wait
        case .present: return .reset
        case .absent: break
        }
        switch e.look {
        case nil: return .look
        case .failed: return .wait
        case .empty: return e.wasReset ? .wait : .reset
        case .damaged:
            switch e.repair {
            case nil: return .repair
            // It could not do its work (a full disk, a busy file): nothing says it would not help.
            case .unknown: return .wait
            case .sound, .faulty: return e.wasReset ? .wait : .reset
            }
        case .opened:
            switch (e.stage, e.repair) {
            case (.failed, nil), (.failedAgain, nil): return .repair
            // The note may be older than the store's last good step, so this launch's check decides.
            case (.failedAgain, .faulty): return e.wasReset ? .use : .reset
            default: return .use
            }
        }
    }

    static func isDamage(_ error: any Error) -> Bool {
        guard let error = error as? DatabaseError else { return false }
        return error.resultCode == SQLITE_CORRUPT || error.resultCode == SQLITE_NOTADB
    }

    // MARK: Damage met inside an open store

    /// The steps the account stands still without. No other read or write counts.
    enum Work: String, Codable, CaseIterable, Sendable {
        case queue, outbox
        /// The write that gives the store to a new device: without it nothing else begins.
        case enrollment
    }

    /// `store-check`, for the device it was written under.
    struct Note: Codable, Equatable, Sendable {
        var device: String
        var stages: [String: Stage] = [:]

        func stage(of work: Work) -> Stage? { stages[work.rawValue] }

        /// The one furthest along, without what this launch noted itself.
        func stage(leavingOut now: Set<Work>) -> Stage? {
            let open = Work.allCases.filter { !now.contains($0) }.compactMap(stage(of:))
            return [.failedAgain, .failed, .repaired].first(where: open.contains)
        }

        /// False when nothing changed.
        mutating func workFailed(_ work: Work) -> Bool {
            switch stage(of: work) {
            case nil: stages[work.rawValue] = .failed
            case .repaired: stages[work.rawValue] = .failedAgain
            case .failed, .failedAgain: return false
            }
            return true
        }

        mutating func repairLeftFault() {
            for work in Work.allCases where stage(of: work) == .failed { stages[work.rawValue] = .repaired }
        }
    }

    // MARK: Repair

    enum RepairResult: CaseIterable, Sendable { case sound, faulty, unknown }

    /// Writes the indexes and the search index again from the tables, which loses nothing, and
    /// checks. It cures wrong entries, not a page that is no page any more: SQLite must read an
    /// index to empty it. On the connection's own queue: it reads the whole file.
    static func repair(directory: URL) async -> RepairResult {
        let path = directory.appending(path: "messages.sqlite").path
        let pool: DatabasePool
        do { pool = try DatabasePool(path: path, label: "Plain.Messages.repair") { db in
            // As in `MessagesStore.open`: what a rebuild frees is wiped.
            try db.execute(sql: "PRAGMA secure_delete = ON")
        } } catch {
            MessagesEngine.logFailure("messages.storeRepair", error)
            return isDamage(error) ? .faulty : .unknown
        }
        defer { try? pool.close() }
        do {
            return try await pool.writeWithoutTransaction { db in
                // One that fails on the damage leaves the other its chance; the check has the last
                // word. `quick_check` would pass over an index that is wrong.
                for sql in ["REINDEX", "INSERT INTO message_search(message_search) VALUES ('rebuild')"] {
                    do { try db.execute(sql: sql) } catch where isDamage(error) {}
                }
                return try String.fetchOne(db, sql: "PRAGMA integrity_check(1)") == "ok" ? .sound : .faulty
            }
        } catch {
            MessagesEngine.logFailure("messages.storeRepair", error)
            return isDamage(error) ? .faulty : .unknown
        }
    }
}

/// `messages.sqlite` takes no caller while a reset of it is not finished.
struct StoreResetOwed: Error {}

extension MessagesStore {
    /// What a reset deletes. `Attachments` holds the unfinished downloads too.
    static let resetNames = ["messages.sqlite", "messages.sqlite-wal", "messages.sqlite-shm", "Attachments", "scratch", "Transfers"]

    static func resetMarkerURL(in directory: URL) -> URL { directory.appending(path: "store-reset") }

    static func resetMarker(in directory: URL) -> StoreRecovery.Marker {
        switch FileRead.stat(at: resetMarkerURL(in: directory)) {
        case .absent: .absent
        case .present: .present
        case .unreadable: .unreadable
        }
    }
}

extension MessagesEngine {
    struct AccountRow: Sendable {
        var accountID: String?
        var deviceID: String?
        var keyHash: Data?
    }

    enum StoreOpening {
        /// Open, and among the session's `provisionalStores`.
        case opened(MessagesStore, AccountRow?)
        /// Gone, with this device's keys: the session enrolls again.
        case reset
        case failed(any Error)
        /// The session changed meanwhile.
        case retired
    }

    /// Opens the store as `StoreRecovery.step` decides: at once when it is sound, after a repair, or
    /// not at all.
    func openStoreOrRecover(_ open: () throws -> MessagesStore) async -> StoreOpening {
        let key = current.key
        var evidence = StoreRecovery.Evidence(marker: storeResetMarker(), look: nil)
        evidence.stage = loadStoreNote()?.stage(leavingOut: storeWorkNotedNow)
        var opened: (store: MessagesStore, row: AccountRow?)?
        var failure: any Error = StoreResetOwed()
        func close() {
            guard let raw = opened?.store else { return }
            if current.key == key { current.provisionalStores.removeAll { $0 === raw } }
            raw.close()
            opened = nil
        }
        while true {
            guard current.key == key, current.live else {
                close()
                return .retired
            }
            evidence.wasReset = storeWasReset
            switch StoreRecovery.step(evidence) {
            case .look:
                do {
                    let raw = try open()
                    opened = (raw, nil)
                    current.provisionalStores.append(raw)
                    let row = try await raw.read { db in
                        // Throwing: a value of another type stops nothing but this look.
                        try Row.fetchOne(db, sql: "SELECT account_id, device_id, device_key_hash FROM account WHERE id = 1").map {
                            AccountRow(
                                accountID: try $0.decodeIfPresent(String.self, at: 0), deviceID: try $0.decodeIfPresent(String.self, at: 1),
                                keyHash: try $0.decodeIfPresent(Data.self, at: 2)
                            )
                        }
                    }
                    opened = (raw, row)
                    evidence.look = row == nil && current.stored?.enrolled == true ? .empty : .opened
                } catch {
                    close()
                    failure = error
                    evidence.look = StoreRecovery.isDamage(error) ? .damaged : .failed
                }
            case .repair:
                let wasOpen = opened != nil
                close()
                let result = await repairStore()
                guard current.key == key, current.live else { return .retired }
                if wasOpen { noteStoreRepair(result) }
                evidence.repair = result
                evidence.look = nil
            case .use:
                guard let opened else { return .failed(failure) }
                return .opened(opened.store, opened.row)
            case .wait:
                close()
                return .failed(failure)
            case .reset:
                close()
                return await resetStore(expected: key) ? .reset : .failed(StoreResetOwed())
            }
        }
    }

    private func repairStore() async -> StoreRecovery.RepairResult {
        #if DEBUG
        if let storeRepairAnswer { return storeRepairAnswer }
        #endif
        guard let directory = config.directory else { return .unknown }
        return await StoreRecovery.repair(directory: directory)
    }

    // MARK: Reset

    func storeResetMarker() -> StoreRecovery.Marker {
        config.directory.map(MessagesStore.resetMarker(in:)) ?? .absent
    }

    /// Finishes a reset the app stopped in; one that cannot go on leaves the store unreadable, which
    /// asks again at each return to Plain.
    func finishStoreReset() async {
        switch storeResetMarker() {
        case .absent:
            // Set by a reset that could not begin; nobody else opens a store for this session.
            if current.stored?.enrolled != true { storeOpenUnreadable = false }
        case .unreadable: storeOpenUnreadable = true
        case .present: _ = await resetStore(expected: current.key)
        }
    }

    /// Deletes the store and this device's keys, and leaves the sign-in, the account key and the
    /// person's own name and photo: the ordinary enrollment then brings back what the account holds.
    /// Only for `StoreRecovery.step`. Every step can run again.
    private func resetStore(expected key: SessionKey) async -> Bool {
        await withLifecycleGateSync {
            guard current.key == key, current.live else { return false }
            do {
                try resetStoreNow()
                storeOpenUnreadable = false
                deviceKeyUnreadable = false
                Self.log.error("store reset: enrolling again")
                return true
            } catch {
                Self.logFailure("messages.storeReset", error)
                storeOpenUnreadable = true
                return false
            }
        }
    }

    private func resetStoreNow() throws {
        func stop(after step: Int) throws {
            #if DEBUG
            if storeResetStopsAfter == step { throw CocoaError(.userCancelled) }
            #endif
        }
        // 1. From here no caller opens the store, and every launch finishes the rest.
        if let directory = config.directory { try DurableFile.publish(Data([1]), at: MessagesStore.resetMarkerURL(in: directory)) }
        storeWasReset = true
        let stores = current.provisionalStores
        current.provisionalStores = []
        for store in stores { store.close() }
        try stop(after: 1)

        // 2. The next list leaves the old device out, before its keys go.
        if var stored = current.stored {
            stored.retireDevice()
            stored.enrolled = false
            // The marks were in the store.
            stored.profileAnnounceOwed?.marked = false
            current.stored = stored
            guard Self.$bound.withValue(current.key, operation: { saveSession() }) else { throw StoreWriteFailed() }
        }
        try stop(after: 2)

        // 3. What waits for the old device on the server can be opened by nobody now.
        for id in try config.secrets.prekeyIDs() { try config.secrets.delete(.prekey(id)) }
        try config.secrets.delete(.deviceKey)
        forgetStoreCaches()
        try stop(after: 3)

        // 4.
        if let directory = config.directory {
            for name in MessagesStore.resetNames {
                let url = directory.appending(path: name)
                try FileRead.removeIfPresent(at: url)
                guard case .absent = FileRead.stat(at: url) else { throw CocoaError(.fileWriteUnknown) }
            }
        }
        if let files = config.shared, !Self.$bound.withValue(current.key, operation: { removeSharedTrustSnapshot(in: files) }) {
            throw CocoaError(.fileWriteUnknown)
        }
        try stop(after: 4)

        // 5.
        try removeStoreRecoveryFiles()
    }

    /// The note goes first: without the marker it would speak of the next store.
    func removeStoreRecoveryFiles() throws {
        storeNote = nil
        storeWorkNotedNow = []
        guard let directory = config.directory else { return }
        if let url = storeNoteURL { try FileRead.removeIfPresent(at: url) }
        try FileRead.removeIfPresent(at: MessagesStore.resetMarkerURL(in: directory))
    }

    /// What this session holds in memory from a store that is gone.
    func forgetStoreCaches() {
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
        current.photosPublished = nil
        current.photoCheckAt = nil
        current.transfersRecovered = false
        current.stagingFolder = nil
        current.openReserves = [:]
        current.checkedSending = []
        current.places = UploadPlaces()
        current.grantingPlaces = (false, false)
        current.uploadReach = [:]
        current.unknownUploads = [:]
        current.commentsDeletingKnown = nil
    }

    // MARK: The note

    private var storeNoteURL: URL? { config.directory?.appending(path: "store-check") }

    /// One that does not decode, or was written under another device, says nothing about this store.
    private func loadStoreNote() -> StoreRecovery.Note? {
        guard let url = storeNoteURL else { return nil }
        if storeNote == nil, case .present(let data) = FileRead.bytes(at: url) {
            storeNote = try? JSONDecoder().decode(StoreRecovery.Note.self, from: data)
        }
        if storeNote?.device != current.stored?.deviceID { storeNote = nil }
        return storeNote
    }

    /// A step of `work` failed. Only the two codes of damage are noted, and only for the store in
    /// use. Right after a repair the ordinary looks run again, so one that did not help is known in
    /// the same launch; what a launch notes leads to a repair or a reset in the next one only.
    func noteStoreFailure(_ work: StoreRecovery.Work, _ error: any Error, in store: SessionStore) {
        guard let s = scope, store.sameLease(s.store) else { return }
        noteStoreFailure(work, error)
    }

    /// Of a store that is not in use yet.
    func noteStoreFailure(_ work: StoreRecovery.Work, _ error: any Error) {
        guard StoreRecovery.isDamage(error), let s = scope, s.live, let device = s.stored?.deviceID else { return }
        var note = loadStoreNote() ?? StoreRecovery.Note(device: device)
        guard note.workFailed(work) else { return }
        storeWorkNotedNow.insert(work)
        saveStoreNote(note)
    }

    /// A step of `work` went through as a whole, its reads and its write: the store serves it.
    func noteStoreSuccess(_ work: StoreRecovery.Work, in store: SessionStore) {
        guard var note = storeNote, note.stage(of: work) != nil, let s = scope, s.live, store.sameLease(s.store),
              note.device == s.stored?.deviceID
        else { return }
        note.stages[work.rawValue] = nil
        storeWorkNotedNow.remove(work)
        saveStoreNote(note)
    }

    private func noteStoreRepair(_ result: StoreRecovery.RepairResult) {
        guard var note = storeNote else { return }
        switch result {
        case .unknown: return
        case .sound: note.stages = [:]
        case .faulty: note.repairLeftFault()
        }
        saveStoreNote(note)
    }

    /// In memory only what is on disk: the next step that fails, or goes through, tries again.
    private func saveStoreNote(_ note: StoreRecovery.Note) {
        do {
            if let url = storeNoteURL {
                if note.stages.isEmpty { try FileRead.removeIfPresent(at: url) } else {
                    try DurableFile.publish(JSONEncoder().encode(note), at: url)
                }
            }
            storeNote = note.stages.isEmpty ? nil : note
        } catch { Self.logFailure("messages.storeNote", error) }
    }
}
